begin;

-- Suspected cross-account purchases require a household-wide decision. The ledger
-- format stays unchanged; old clients also cannot book or dismiss a held capture.
create table public.mora_capture_conflicts (
  id uuid primary key default extensions.gen_random_uuid(),
  household_id uuid not null references public.mora_households(id) on delete cascade,
  capture_ids uuid[] not null check (cardinality(capture_ids)>=2),
  revision integer not null default 1,
  state text not null default 'pending' check (state in ('pending','resolved','merged')),
  keep_capture_id uuid,
  keep_all boolean not null default false,
  created_at timestamptz not null default now(),
  resolved_at timestamptz
);
alter table public.mora_capture_conflicts enable row level security;
revoke all on public.mora_capture_conflicts from public, anon, authenticated;
create index mora_capture_conflicts_pending on public.mora_capture_conflicts(household_id) where state='pending';
alter table public.mora_captures add column conflict_id uuid references public.mora_capture_conflicts(id);
create index mora_captures_conflict on public.mora_captures(conflict_id) where conflict_id is not null;

-- Automatic deduplication is only safe inside the same routed account. Across
-- accounts, even two different automations must go through the choice below.
create or replace function public.mora_wallet_duplicate_transaction(c public.mora_captures, snap jsonb) returns uuid
language sql stable set search_path = '' as $$
  select case when count(*)=1 then (array_agg((tx->>'id')::uuid))[1] end
  from jsonb_array_elements(snap->'transactions') tx
  join jsonb_array_elements(snap->'accounts') a on a->>'id'=tx->>'accountID'
  left join public.mora_captures o
    on o.id = case when tx->>'externalID' ~* '^wallet:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                   then substr(tx->>'externalID',8)::uuid end
   and o.household_id=c.household_id and o.id<>c.id and o.state='recorded' and o.phone_token_id=c.phone_token_id
   and public.mora_capture_sources_differ(o,c)
  where c.state='pending'
    -- One expense absorbs at most one duplicate per channel.
    and not exists(select 1 from public.mora_captures d where d.id<>c.id and d.state='duplicate'
      and d.household_id=c.household_id and d.transaction_id=(tx->>'id')::uuid
      and d.capture_source=c.capture_source)
    and public.mora_parse_payment_amount(c.amount_text)>0 and c.currency<>''
    and regexp_replace(lower(c.merchant),'[^[:alnum:]]','','g')<>''
    and (tx->>'accountID')::uuid=c.account_id
    and tx->>'kind'='expense' and (tx->>'id')::uuid<>c.id
    and ((c.wallet_notification and (tx->>'accountID')::uuid=c.account_id
          and abs(extract(epoch from ((tx->>'date')::timestamptz-c.occurred_at)))<=120)
      or (o.id is not null and abs(extract(epoch from ((tx->>'date')::timestamptz-c.occurred_at)))<=600))
    and (public.mora_merchant_names_match(public.mora_merchant_identity(tx->>'merchant'),public.mora_merchant_identity(c.merchant))
         or (o.id is not null and public.mora_merchant_names_match(public.mora_merchant_identity(o.merchant),public.mora_merchant_identity(c.merchant))))
    and coalesce(tx->'conversion'->>'originalCurrency',a->>'currency')=c.currency
    and -coalesce(tx->'conversion'->>'originalAmount',tx->'sameCurrencyFee'->>'originalAmount',tx->>'amount')::numeric=
        public.mora_parse_payment_amount(c.amount_text)
$$;

create or replace function public.mora_pending_sibling(c public.mora_captures) returns public.mora_captures
language sql stable set search_path = '' as $$
  select case when count(*)=1 then (array_agg(o))[1] end
  from public.mora_captures o
  where c.state='pending' and o.state='pending' and o.id<>c.id
    and o.household_id=c.household_id and o.phone_token_id=c.phone_token_id
    and o.account_id=c.account_id
    and public.mora_capture_sources_differ(o,c)
    and public.mora_parse_payment_amount(c.amount_text)>0
    and public.mora_parse_payment_amount(o.amount_text)=public.mora_parse_payment_amount(c.amount_text)
    and c.currency<>'' and o.currency=c.currency
    and abs(extract(epoch from (o.occurred_at-c.occurred_at)))<=600
    and public.mora_merchant_names_match(public.mora_merchant_identity(o.merchant),public.mora_merchant_identity(c.merchant))
$$;

-- Generic words such as "market" or "shop" alone are not merchant identity.
-- Normalize processor prefixes, abbreviations and known transit aliases first.
create function public.mora_conflict_merchants_match(a text,b text) returns boolean
language sql immutable set search_path = '' as $$
  select x<>'' and y<>'' and (x=y
    or (least(length(x),length(y))>=5 and (position(x in y)>0 or position(y in x)>0))
    or (least(length(x),length(y))>=5 and left(x,5)=left(y,5) and left(x,5) ~ '[[:alpha:]]{3}'))
  from (select regexp_replace(lower(regexp_replace(public.mora_merchant_identity(a),
          '^(SQ|TST|PAYPAL|SP)[[:space:]]*\*[[:space:]]*','','i')),'[^[:alnum:]]','','g') x,
        regexp_replace(lower(regexp_replace(public.mora_merchant_identity(b),
          '^(SQ|TST|PAYPAL|SP)[[:space:]]*\*[[:space:]]*','','i')),'[^[:alnum:]]','','g') y) names
$$;
revoke all on function public.mora_conflict_merchants_match(text,text) from public,anon,authenticated;

create function public.mora_detect_capture_conflict(c public.mora_captures, snap jsonb) returns uuid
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
      and o.state in ('pending','recorded') and o.account_id<>c.account_id
      and o.currency=c.currency and public.mora_parse_payment_amount(o.amount_text)=public.mora_parse_payment_amount(c.amount_text)
      and abs(extract(epoch from(o.occurred_at-c.occurred_at)))<=120
      and public.mora_conflict_merchants_match(o.merchant,c.merchant)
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

create function public.mora_guard_capture_conflict() returns trigger
language plpgsql set search_path = '' as $$
declare snap jsonb; group_id uuid; sibling public.mora_captures;
begin
  -- Every entry point takes the household lock, including late completion, rerouting
  -- and clients running older versions. A pending decision cannot be bypassed.
  select snapshot into snap from public.mora_households where id=new.household_id for update;
  if new.conflict_id is not null then
    if exists(select 1 from public.mora_capture_conflicts where id=new.conflict_id and state='pending') then
      if tg_op='UPDATE' and new.state is distinct from old.state then
        raise exception 'Возможный дубликат: сначала выберите счёт на Mac или iPhone';
      end if;
      if new.state='pending' then new.reason:='Возможный дубликат: выберите счёт'; end if;
    end if;
    return new;
  end if;
  if new.state<>'pending' or (tg_op='UPDATE' and new.merchant is not distinct from old.merchant
    and new.amount_text is not distinct from old.amount_text and new.currency is not distinct from old.currency
    and new.account_id is not distinct from old.account_id) then return new; end if;
  -- First absorb another channel of the same account, even while that account is
  -- part of a question. This keeps three notifications from becoming three choices.
  if public.mora_wallet_duplicate_transaction(new,snap) is not null then return new; end if;
  sibling:=public.mora_pending_sibling(new);
  if sibling.id is not null then return new; end if;
  group_id:=public.mora_detect_capture_conflict(new,snap);
  if group_id is not null then new.conflict_id:=group_id; new.reason:='Возможный дубликат: выберите счёт'; end if;
  return new;
end $$;
revoke all on function public.mora_guard_capture_conflict() from public,anon,authenticated;
-- Alphabetical trigger ordering: this guard runs before the ordinary matcher.
create trigger mora_guard_capture_conflict before insert or update on public.mora_captures
  for each row execute function public.mora_guard_capture_conflict();

create or replace function public.mora_match_wallet_notification() returns trigger
language plpgsql set search_path = '' as $$
declare snap jsonb; matched uuid; sibling public.mora_captures;
begin
  if exists(select 1 from public.mora_capture_conflicts where id=new.conflict_id and state='pending') then return new; end if;
  if new.state='pending' and new.phone_token_id is not null then
    select snapshot into snap from public.mora_households where id=new.household_id for update;
    matched := public.mora_wallet_duplicate_transaction(new,snap);
    if matched is not null then
      new.state := 'duplicate'; new.transaction_id := matched; new.reason := null; new.duplicate_of := null;
      return new;
    end if;
    sibling := public.mora_pending_sibling(new);
    if sibling.id is not null then
      if exists(select 1 from public.mora_capture_conflicts where id=sibling.conflict_id and state='pending') then
        new.state:='duplicate'; new.duplicate_of:=sibling.id; new.reason:=null;
        return new;
      end if;
      if public.mora_capture_ready(new) and not public.mora_capture_ready(sibling)
         or (public.mora_capture_ready(new) = public.mora_capture_ready(sibling)
             and (new.created_at, new.id) < (sibling.created_at, sibling.id)) then
        -- The sibling is the duplicate; it is no longer pending, so this does not recurse.
        update public.mora_captures set state='duplicate', duplicate_of=new.id, reason=null where id=sibling.id;
      else
        new.state := 'duplicate'; new.duplicate_of := sibling.id; new.reason := null;
      end if;
    end if;
  end if;
  return new;
end $$;

create or replace function public.mora_capture_payment_from_source(p_token text, p_event_id uuid, p_amount text, p_currency text,
  p_merchant text, p_occurred_at timestamptz, p_card text, p_source text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare t public.mora_phone_tokens; capture public.mora_captures; snap jsonb; account jsonb;
  amount numeric; reason text; currency_inferred boolean := false;
  v_card text; v_card_id uuid; v_route uuid; v_target uuid; v_unlinked boolean := false; known_source text;
begin
  if p_source is null or p_source not in ('legacy','wallet_transaction','wallet_notification','bank_sms','bank_notification','bank_message') then
    raise exception 'Invalid capture source';
  end if;
  if p_token is null or length(p_token) <> 64 then raise exception 'Invalid phone token' using errcode = '42501'; end if;
  select * into t from public.mora_phone_tokens where token_hash = extensions.digest(p_token,'sha256') and revoked_at is null;
  if t.id is null or not exists(select 1 from public.mora_members where household_id=t.household_id and user_id=t.user_id) then
    raise exception 'Invalid phone token' using errcode = '42501';
  end if;
  select snapshot into snap from public.mora_households where id=t.household_id for update;
  select * into capture from public.mora_captures where phone_token_id=t.id and event_id=p_event_id;
  if capture.id is not null then return jsonb_build_object('id',capture.id,'state',capture.state,'duplicate',true); end if;
  if p_event_id is null or p_occurred_at is null or not isfinite(p_occurred_at) or
    length(coalesce(p_amount,'')) > 64 or length(coalesce(p_merchant,'')) > 300 or length(coalesce(p_currency,'')) > 10
    or length(coalesce(p_card,'')) > 400 then
    raise exception 'Invalid payment input';
  end if;
  if (select count(*) from public.mora_captures where phone_token_id=t.id and created_at > now()-interval '1 day') >= 500 then
    raise exception 'Phone daily limit reached' using errcode = '54000';
  end if;
  p_amount := trim(coalesce(p_amount,'')); p_currency := upper(trim(coalesce(p_currency,''))); p_merchant := trim(coalesce(p_merchant,''));
  if p_currency = '' then
    p_currency := coalesce(public.mora_parse_payment_currency(p_amount),'');
    currency_inferred := p_currency <> '';
  end if;
  amount := public.mora_parse_payment_amount(p_amount);

  v_target := t.account_id;
  v_card := public.mora_normalize_card(p_card);
  -- No real default account is offered for an unidentified card. Older clients
  -- also see an unavailable account and cannot automatically book this purchase.
  if t.require_card and v_card is null then v_target := '00000000-0000-0000-0000-000000000000'::uuid; end if;
  if v_card is not null then
    select id into v_card_id from public.mora_wallet_cards where phone_token_id=t.id and card_key=lower(v_card);
    if v_card_id is null then
      if (select count(*) from public.mora_wallet_cards where phone_token_id=t.id) >= 50 then
        raise exception 'Too many Wallet cards for this phone key' using errcode = '54000';
      end if;
      insert into public.mora_wallet_cards(household_id, phone_token_id, card_key, card)
        values (t.household_id, t.id, lower(v_card), v_card) returning id into v_card_id;
    else
      update public.mora_wallet_cards set last_seen_at = now() where id = v_card_id;
    end if;
    v_route := public.mora_route_account(v_card_id, p_currency, snap);
    -- An unknown currency cannot be linked yet; the review supplies it.
    if v_route is not null then v_target := v_route; elsif p_currency <> '' then v_unlinked := true; end if;
  end if;

  -- Legacy installed clients omit the automation source. Recover it only from
  -- unambiguous, previously confirmed evidence for this exact phone/card alias.
  if p_source='legacy' then
    select case when count(distinct c.capture_source)=1 then min(c.capture_source) end into known_source
      from public.mora_captures c where c.card_id=v_card_id and c.phone_token_id=t.id
        and c.capture_source not in ('legacy','bank_message');
    p_source:=coalesce(known_source,case when v_card ~ ' ··[0-9]{4}$' then 'bank_message' else 'legacy' end);
  end if;

  select a into account from jsonb_array_elements(snap->'accounts') a where (a->>'id')::uuid=v_target;
  reason := case when t.require_card and v_card is null then 'Не определена карта оплаты: выберите счёт'
    else public.mora_capture_reason(p_amount, p_currency, p_merchant, account, v_unlinked) end;
  insert into public.mora_captures(household_id,phone_token_id,event_id,account_id,merchant,amount_text,currency,occurred_at,state,reason,card_id,capture_source,wallet_notification)
    values(t.household_id,t.id,p_event_id,v_target,p_merchant,p_amount,p_currency,p_occurred_at,'pending',reason,v_card_id,p_source,p_source='wallet_notification') returning * into capture;
  reason:=capture.reason;
  if reason is null and capture.state='pending' then
    capture.transaction_id := public.mora_append_payment(t.household_id,capture.id,v_target,amount,p_currency,p_merchant,p_occurred_at,concat_ws(' · ',t.label,v_card));
    update public.mora_captures set state='recorded',transaction_id=capture.transaction_id where id=capture.id;
    capture.state := 'recorded';
  end if;
  return jsonb_build_object('id',capture.id,'state',capture.state,'duplicate',capture.state='duplicate',
    'reason',case when capture.state='duplicate' then null when currency_inferred and reason='Валюта покупки отличается от валюты счета' then null else reason end,
    'currency',nullif(p_currency,''),'currency_inferred',currency_inferred,
    'card',v_card,'card_linked',v_card is not null and not v_unlinked,
    'next_step',case when capture.state='duplicate' then null when v_unlinked then 'mora_link_card'
      when currency_inferred and reason='Валюта покупки отличается от валюты счета' then 'mora_conversion' else null end);
end $$;

-- Wrap the full validator, so an old app cannot book one side while another
-- device is choosing. No duplication of the existing money/conversion checks.
alter function public.mora_review_capture(uuid,uuid,jsonb) rename to mora_review_uncontested_capture;
revoke all on function public.mora_review_uncontested_capture(uuid,uuid,jsonb) from public,anon,authenticated;
create function public.mora_review_capture(p_household_id uuid,p_capture_id uuid,p_transaction jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.mora_require_member(p_household_id);
  perform 1 from public.mora_households where id=p_household_id for update;
  if exists(select 1 from public.mora_captures c join public.mora_capture_conflicts g on g.id=c.conflict_id
    where c.id=p_capture_id and c.household_id=p_household_id and g.state='pending') then
    raise exception 'Возможный дубликат: сначала выберите счёт на Mac или iPhone';
  end if;
  return public.mora_review_uncontested_capture(p_household_id,p_capture_id,p_transaction);
end $$;
revoke all on function public.mora_review_capture(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.mora_review_capture(uuid,uuid,jsonb) to authenticated;

alter function public.mora_list_pending(uuid) rename to mora_list_uncontested_pending;
revoke all on function public.mora_list_uncontested_pending(uuid) from public,anon,authenticated;
create function public.mora_list_pending(p_household_id uuid) returns jsonb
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
    'reason','Возможный дубликат: выберите счёт','label',t.label,'card',w.card,'card_linked',true,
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

create or replace function public.mora_get_status(p_household_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.mora_require_member(p_household_id);
  return (select jsonb_build_object('version',h.version,'pending_count',jsonb_array_length(public.mora_list_pending(p_household_id)))
    from public.mora_households h where h.id=p_household_id);
end $$;

-- Both decisions are atomic with the snapshot and all capture states. Quote only
-- the unbooked winner on the client; a previously booked winner keeps its exact fee.
create function public.mora_resolve_capture_conflict(p_household_id uuid,p_conflict_id uuid,p_revision integer,
  p_keep_capture_id uuid,p_keep_all boolean,p_transactions jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare g public.mora_capture_conflicts; c public.mora_captures; snap jsonb; tx jsonb; winner uuid; losers uuid[]; selected_ids uuid[];
begin
  perform public.mora_require_member(p_household_id);
  select snapshot into snap from public.mora_households where id=p_household_id for update;
  select * into g from public.mora_capture_conflicts where id=p_conflict_id and household_id=p_household_id for update;
  if g.id is null then raise exception 'Вопрос о дубликате больше не найден. Обновите список.'; end if;
  -- A lost response or a simultaneous reviewer always gets the first committed decision.
  if g.state='resolved' then return public.mora_envelope(p_household_id); end if;
  if g.state<>'pending' or g.revision<>p_revision then raise exception 'Список возможных дублей изменился. Обновите список.'; end if;
  if p_keep_all is null or (p_keep_all and p_keep_capture_id is not null)
    or (not p_keep_all and (p_keep_capture_id is null or not p_keep_capture_id=any(g.capture_ids))) then raise exception 'Выберите счёт'; end if;
  if jsonb_typeof(p_transactions) is distinct from 'array' or jsonb_array_length(p_transactions)>cardinality(g.capture_ids) then
    raise exception 'Invalid reviewed transactions'; end if;
  selected_ids:=case when p_keep_all then g.capture_ids else array[p_keep_capture_id] end;
  update public.mora_capture_conflicts set state='resolved',keep_capture_id=p_keep_capture_id,keep_all=p_keep_all,resolved_at=now() where id=g.id;
  for c in select * from public.mora_captures where household_id=p_household_id and id=any(selected_ids) order by id loop
    if c.state='recorded' then
      if not exists(select 1 from jsonb_array_elements(snap->'transactions') t where (t->>'id')::uuid=c.transaction_id) then
        raise exception 'Операция была удалена. Обновите список.';
      end if;
    elsif c.state='pending' then
      if (select count(*) from jsonb_array_elements(p_transactions) t where (t->>'id')::uuid=c.id)<>1 then
        raise exception 'Не получен пересчёт для выбранного счёта';
      end if;
      select t into tx from jsonb_array_elements(p_transactions) t where (t->>'id')::uuid=c.id;
      if tx->>'kind' is distinct from 'expense' or (tx->>'accountID')::uuid is distinct from c.account_id
        or coalesce(tx->'conversion'->>'originalCurrency',c.currency) is distinct from c.currency
        or -coalesce(tx->'conversion'->>'originalAmount',tx->'sameCurrencyFee'->>'originalAmount',tx->>'amount')::numeric
          is distinct from public.mora_parse_payment_amount(c.amount_text) then raise exception 'Выбранная операция изменилась. Обновите список.'; end if;
      perform public.mora_review_capture(p_household_id,c.id,tx);
    else raise exception 'Операция больше не доступна для выбора. Обновите список.';
    end if;
  end loop;
  if not p_keep_all then
    select transaction_id into winner from public.mora_captures where id=p_keep_capture_id;
    select coalesce(array_agg(transaction_id) filter(where transaction_id is not null),'{}') into losers
      from public.mora_captures where household_id=p_household_id and id=any(g.capture_ids) and id<>p_keep_capture_id;
    select snapshot into snap from public.mora_households where id=p_household_id;
    snap:=jsonb_set(snap,'{transactions}',coalesce((select jsonb_agg(t) from jsonb_array_elements(snap->'transactions') t
      where not (t->>'id')::uuid=any(losers)),'[]'));
    perform public.mora_validate_snapshot(snap);
    -- Preserve import history as evidence. The removed row becomes a missing row in
    -- its original import, exactly as with a manual deletion, never a new purchase.
    update public.mora_captures set state='duplicate',transaction_id=winner,duplicate_of=p_keep_capture_id,reason=null
      where household_id=p_household_id and id=any(g.capture_ids) and id<>p_keep_capture_id;
    update public.mora_captures set transaction_id=winner where household_id=p_household_id
      and state='duplicate' and transaction_id=any(losers);
    update public.mora_households set snapshot=snap,version=version+1,updated_at=now() where id=p_household_id;
  else
    update public.mora_captures set reason=null where household_id=p_household_id and id=any(g.capture_ids);
  end if;
  return public.mora_envelope(p_household_id);
end $$;
revoke all on function public.mora_resolve_capture_conflict(uuid,uuid,integer,uuid,boolean,jsonb) from public,anon,authenticated;
grant execute on function public.mora_resolve_capture_conflict(uuid,uuid,integer,uuid,boolean,jsonb) to authenticated;

-- Discover recent already-booked pairs without deleting or moving any expense.
-- Re-running detection for a pair the user has resolved is explicitly excluded.
do $$
declare c public.mora_captures; snap jsonb; group_id uuid;
begin
  for c in select * from public.mora_captures where state='recorded' and conflict_id is null
    and created_at>=now()-interval '14 days' order by created_at,id loop
    select snapshot into snap from public.mora_households where id=c.household_id for update;
    if not exists(select 1 from public.mora_captures where id=c.id and conflict_id is not null) then
      group_id:=public.mora_detect_capture_conflict(c,snap);
      if group_id is not null then update public.mora_captures set conflict_id=group_id where id=c.id; end if;
    end if;
  end loop;
end $$;
commit;
