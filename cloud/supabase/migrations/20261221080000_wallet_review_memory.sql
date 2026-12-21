begin;

-- Use the original decisions directly, including decisions made before this release.
-- A pair belongs to two particular labels/channels on one phone, not a global
-- merchant dictionary. Keep-all cancels an earlier keep-one for this exact pair.
create function public.mora_remembered_pair(a public.mora_captures, b public.mora_captures) returns boolean
language sql stable set search_path = '' as $$
  select coalesce((
    select not g.keep_all and g.keep_capture_id=any(g.capture_ids)
    from public.mora_capture_conflicts g
    join public.mora_captures x on x.id=any(g.capture_ids)
    join public.mora_captures y on y.id=any(g.capture_ids) and y.id<>x.id
    where g.household_id=a.household_id and g.state='resolved' and cardinality(g.capture_ids)=2
      and x.household_id=g.household_id and y.household_id=g.household_id
      and x.phone_token_id=a.phone_token_id and y.phone_token_id=b.phone_token_id
      and x.account_id=a.account_id and y.account_id=b.account_id
      and x.currency=a.currency and y.currency=b.currency
      and x.card_id=a.card_id and y.card_id=b.card_id
      and x.capture_source=a.capture_source and y.capture_source=b.capture_source
      and lower(btrim(x.merchant))=lower(btrim(a.merchant))
      and lower(btrim(y.merchant))=lower(btrim(b.merchant))
    order by g.resolved_at desc,g.id desc limit 1
  ),false)
$$;
revoke all on function public.mora_remembered_pair(public.mora_captures,public.mora_captures) from public,anon,authenticated;

-- Before the ordinary conflict guard, only on new purchases. Never rewrite
-- outstanding questions. Require a single candidate across pending AND booked
-- purchases, and check the original expense even after a conversion or edit.
create function public.mora_apply_review_memory() returns trigger
language plpgsql set search_path = '' as $$
declare snap jsonb; other public.mora_captures; paid numeric;
begin
  if new.state<>'pending' or new.conflict_id is not null or new.card_id is null
    or new.phone_token_id is null or new.currency='' or btrim(new.merchant)=''
    or new.capture_source not in ('bank_sms','bank_notification','wallet_transaction','wallet_notification')
    then return new; end if;
  paid:=public.mora_parse_payment_amount(new.amount_text);
  if paid is null or paid<=0 then return new; end if;
  select snapshot into snap from public.mora_households where id=new.household_id for update;
  if public.mora_route_account(new.card_id,new.currency,snap) is distinct from new.account_id then return new; end if;
  select ((array_agg(o))[1]).* into other from public.mora_captures o
    where o.household_id=new.household_id and o.phone_token_id=new.phone_token_id
      and o.state in ('pending','recorded') and o.currency=new.currency
      and o.occurred_at>=date_trunc('minute',new.occurred_at)
      and o.occurred_at<date_trunc('minute',new.occurred_at)+interval '1 minute'
      and public.mora_parse_payment_amount(o.amount_text)=paid
    having count(*)=1;
  if other.id is null or other.account_id<>new.account_id or other.conflict_id is not null
    or not public.mora_capture_sources_differ(other,new)
    or public.mora_route_account(other.card_id,other.currency,snap) is distinct from new.account_id
    or not public.mora_remembered_pair(other,new)
    or exists(select 1 from public.mora_captures d where d.household_id=new.household_id
      and d.state='duplicate' and d.capture_source=new.capture_source
      and (d.duplicate_of=other.id or d.transaction_id=other.transaction_id))
    then return new; end if;
  if other.state='recorded' and not exists(
    select 1 from jsonb_array_elements(snap->'transactions') tx
    join jsonb_array_elements(snap->'accounts') a on a->>'id'=tx->>'accountID'
    where (tx->>'id')::uuid=other.transaction_id and tx->>'kind'='expense'
      and (tx->>'accountID')::uuid=new.account_id
      and date_trunc('minute',(tx->>'date')::timestamptz)=date_trunc('minute',new.occurred_at)
      and coalesce(tx->'conversion'->>'originalCurrency',a->>'currency')=new.currency
      and -coalesce(tx->'conversion'->>'originalAmount',tx->'sameCurrencyFee'->>'originalAmount',tx->>'amount')::numeric=paid
  ) then return new; end if;
  new.state:='duplicate'; new.duplicate_of:=other.id;
  new.transaction_id:=other.transaction_id; new.reason:=null;
  return new;
end $$;
revoke all on function public.mora_apply_review_memory() from public,anon,authenticated;
create trigger mora_apply_review_memory before insert on public.mora_captures
  for each row execute function public.mora_apply_review_memory();

-- The separate action always requires an explicitly chosen account. Dismiss
-- before rerouting so there is no window in which this capture can be booked.
create function public.mora_dismiss_and_link_card(p_household_id uuid,p_capture_id uuid,
  p_card_id uuid,p_currency text,p_account_id uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
declare c public.mora_captures; snap jsonb; linked uuid;
begin
  perform public.mora_require_member(p_household_id);
  select snapshot into snap from public.mora_households where id=p_household_id for update;
  select * into c from public.mora_captures where id=p_capture_id and household_id=p_household_id for update;
  if c.id is null or c.card_id is null or c.card_id is distinct from p_card_id
    or c.currency is distinct from p_currency or c.currency !~ '^[A-Z]{3}$'
    or p_account_id is null or c.conflict_id is not null then raise exception 'Invalid Wallet review'; end if;
  linked:=public.mora_route_account(c.card_id,c.currency,snap);
  if c.state='dismissed' and linked=p_account_id then return true; end if;
  if c.state<>'pending' or linked is not null then raise exception 'Wallet review changed'; end if;
  update public.mora_captures set state='dismissed' where id=c.id;
  perform public.mora_set_wallet_route(p_household_id,c.card_id,null,null,c.currency,p_account_id);
  return true;
end $$;
revoke all on function public.mora_dismiss_and_link_card(uuid,uuid,uuid,text,uuid) from public,anon,authenticated;
grant execute on function public.mora_dismiss_and_link_card(uuid,uuid,uuid,text,uuid) to authenticated;
commit;
notify pgrst, 'reload schema';
