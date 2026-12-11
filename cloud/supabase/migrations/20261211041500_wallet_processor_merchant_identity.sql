begin;

-- Wallet display names omit the payment processor while card descriptors retain
-- it ("SPO* Hybridcoffee-Theheigh" / "Hybrid Coffee & Kitchen"). Strip only
-- known, star-delimited prefixes before the existing conservative name match.
-- All account, source, phone, amount, currency, time and ambiguity checks remain.
create or replace function public.mora_merchant_identity(merchant text) returns text
language sql immutable set search_path = '' as $$
  select case
    when compact like 'mtanyct%' or compact='metropolitantransportationauthority' then 'mta nyct'
    when compact like 'pathtapp%' or compact='portauthorityofnewyorknewjersey' then 'path tapp'
    else descriptor end
  from (select descriptor, regexp_replace(lower(descriptor),'[^[:alnum:]]','','g') compact
    from (select regexp_replace(coalesce(merchant,''),
      '^[[:space:]]*(SQ|TST|PAYPAL|SP|SPO)[[:space:]]*\*[[:space:]]*','','i') descriptor) cleaned) names
$$;
revoke all on function public.mora_merchant_identity(text) from public,anon,authenticated;

-- Strong purchase details can identify a possible duplicate even when names
-- disagree. Keep the existing shared review and atomic keep-one/keep-all flow;
-- never merge these captures automatically. The same phone, routed account,
-- original amount/currency and UTC minute must match across different sources.
create or replace function public.mora_detect_capture_conflict(c public.mora_captures, snap jsonb) returns uuid
language plpgsql set search_path = '' as $$
declare ids uuid[]; groups uuid[]; group_id uuid;
begin
  if c.phone_token_id is null or c.state not in ('pending','recorded') or c.currency=''
    or public.mora_parse_payment_amount(c.amount_text) is null
    or public.mora_parse_payment_amount(c.amount_text)<=0 or btrim(c.merchant)='' then return null; end if;
  -- Never guess an account from an unlinked card or from a phone's legacy default.
  if c.card_id is null or public.mora_route_account(c.card_id,c.currency,snap) is distinct from c.account_id
    or not exists(select 1 from jsonb_array_elements(snap->'accounts') a
      where (a->>'id')::uuid=c.account_id and not coalesce((a->>'archived')::boolean,false)) then return null; end if;
  select array_agg(o.id),array_agg(distinct o.conflict_id) filter(where o.conflict_id is not null) into ids,groups
    from public.mora_captures o
    where o.household_id=c.household_id and o.phone_token_id=c.phone_token_id and o.id<>c.id
      and o.state in ('pending','recorded')
      and o.currency=c.currency and public.mora_parse_payment_amount(o.amount_text)=public.mora_parse_payment_amount(c.amount_text)
      and ((o.account_id<>c.account_id
            and abs(extract(epoch from(o.occurred_at-c.occurred_at)))<=120
            and public.mora_conflict_merchants_match(o.merchant,c.merchant))
        or (o.account_id=c.account_id
            and date_trunc('minute',o.occurred_at)=date_trunc('minute',c.occurred_at)
            and public.mora_capture_sources_differ(o,c)
            and not public.mora_merchant_names_match(
              public.mora_merchant_identity(o.merchant),public.mora_merchant_identity(c.merchant))))
      and o.card_id is not null and public.mora_route_account(o.card_id,o.currency,snap)=o.account_id
      and exists(select 1 from jsonb_array_elements(snap->'accounts') a
        where (a->>'id')::uuid=o.account_id and not coalesce((a->>'archived')::boolean,false))
      and (o.state='pending' or exists(select 1 from jsonb_array_elements(snap->'transactions') tx
        where (tx->>'id')::uuid=o.transaction_id and tx->>'kind'='expense'));
  if ids is null then return null; end if;
  -- Join an existing open question; later notifications must not create more rows.
  select id into group_id from public.mora_capture_conflicts
    where household_id=c.household_id and id=any(coalesce(groups,'{}')) and state='pending' order by created_at,id limit 1;
  select array_agg(distinct id order by id) into ids from (
    select unnest(ids||array[c.id]) id
    union select unnest(g.capture_ids) from public.mora_capture_conflicts g
      where g.household_id=c.household_id and g.id=any(coalesce(groups,'{}')) and g.state='pending'
  ) all_ids;
  if group_id is null then
    insert into public.mora_capture_conflicts(household_id,capture_ids) values(c.household_id,ids) returning id into group_id;
  else
    update public.mora_capture_conflicts set capture_ids=ids, revision=revision+1 where id=group_id;
  end if;
  update public.mora_capture_conflicts set state='merged',resolved_at=now()
    where household_id=c.household_id and id=any(coalesce(groups,'{}')) and id<>group_id and state='pending';
  update public.mora_captures set conflict_id=group_id where household_id=c.household_id and id=any(ids) and id<>c.id and conflict_id is distinct from group_id;
  return group_id;
end $$;
revoke all on function public.mora_detect_capture_conflict(public.mora_captures,jsonb) from public,anon,authenticated;

create or replace function public.mora_list_pending(p_household_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare ordinary jsonb; questions jsonb; snap jsonb;
begin
  perform public.mora_require_member(p_household_id);
  select snapshot into snap from public.mora_households where id=p_household_id;
  select coalesce(jsonb_agg(item),'[]') into ordinary
    from jsonb_array_elements(public.mora_list_uncontested_pending(p_household_id)) item
    where not exists(select 1 from public.mora_captures c join public.mora_capture_conflicts g on g.id=c.conflict_id
      where c.id=(item->>'id')::uuid and g.state='pending');
  select coalesce(jsonb_agg(jsonb_build_object(
    'id',c.id,'merchant',c.merchant,'amount',c.amount_text,'currency',c.currency,
    'account_id','00000000-0000-0000-0000-000000000000','date',to_char(c.occurred_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"'),
    'reason','Возможный дубликат: проверьте записи','label',t.label,'card',w.card,'card_linked',true,
    'potential_duplicate',jsonb_build_object('id',g.id,'revision',g.revision,'candidates',(
      select jsonb_agg(jsonb_build_object('id',o.id,'merchant',o.merchant,'amount',o.amount_text,'currency',o.currency,
        'account_id',o.account_id,'date',to_char(o.occurred_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"'),
        'label',ot.label,'card',ow.card,
        'transaction',(select tx from jsonb_array_elements(snap->'transactions') tx where (tx->>'id')::uuid=o.transaction_id))
        order by o.occurred_at,o.id)
      from public.mora_captures o join public.mora_phone_tokens ot on ot.id=o.phone_token_id
        left join public.mora_wallet_cards ow on ow.id=o.card_id
      where o.household_id=p_household_id and o.id=any(g.capture_ids))
    )) order by g.created_at desc),'[]') into questions
    from public.mora_capture_conflicts g
    join public.mora_captures c on c.id=g.capture_ids[1]
    join public.mora_phone_tokens t on t.id=c.phone_token_id
    left join public.mora_wallet_cards w on w.id=c.card_id
    where g.household_id=p_household_id and g.state='pending';
  return questions||ordinary;
end $$;
revoke all on function public.mora_list_pending(uuid) from public,anon,authenticated;
grant execute on function public.mora_list_pending(uuid) to authenticated;

-- No historical financial data is changed or reviewed by this migration.
commit;
