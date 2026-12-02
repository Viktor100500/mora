begin;

-- A purchase is routed by one rule: its card label and its currency choose the
-- account. Before, a card had a main account (catching every currency, converted)
-- plus optional accounts per currency; that was hard to set up and wrong for banks
-- that debit each currency from a different account of the same card.
--
-- Now every (card label, currency) pair is linked separately. A pair without a
-- link waits for the user once; the account chosen then is remembered. An account
-- in another currency is allowed and converted, as for any purchase.
-- Existing links become pairs: the main account for its own currency and each
-- per-currency account for its currency. Other currencies ask once.

create table public.mora_wallet_routes (
  card_id uuid not null references public.mora_wallet_cards(id) on delete cascade,
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  account_id uuid not null,
  primary key (card_id, currency)
);
alter table public.mora_wallet_routes enable row level security;
revoke all on public.mora_wallet_routes from anon, authenticated;

insert into public.mora_wallet_routes(card_id, currency, account_id)
  select w.id, a->>'currency', w.account_id
  from public.mora_wallet_cards w join public.mora_households h on h.id=w.household_id
  cross join lateral jsonb_array_elements(h.snapshot->'accounts') a
  where w.account_id is not null and (a->>'id')::uuid=w.account_id and a->>'currency' ~ '^[A-Z]{3}$'
  on conflict do nothing;
insert into public.mora_wallet_routes(card_id, currency, account_id)
  select l.card_id, a->>'currency', l.account_id
  from public.mora_wallet_card_accounts l join public.mora_wallet_cards w on w.id=l.card_id
  join public.mora_households h on h.id=w.household_id
  cross join lateral jsonb_array_elements(h.snapshot->'accounts') a
  where (a->>'id')::uuid=l.account_id and a->>'currency' ~ '^[A-Z]{3}$'
  on conflict do nothing;

drop function public.mora_configure_wallet_card(uuid,uuid,uuid,text,uuid,uuid[]);
drop function public.mora_set_wallet_card_accounts(uuid,uuid,uuid[]);
drop function public.mora_card_account(uuid,uuid,text,jsonb);
drop table public.mora_wallet_card_accounts;
-- The card no longer has an account of its own; routes replace it.
alter table public.mora_wallet_cards drop column account_id;

-- The active account linked to this card label for this currency.
create function public.mora_route_account(p_card_id uuid, p_currency text, p_snapshot jsonb) returns uuid
language sql stable set search_path = '' as $$
  select r.account_id from public.mora_wallet_routes r
    join lateral jsonb_array_elements(p_snapshot->'accounts') a on (a->>'id')::uuid=r.account_id
    where r.card_id=p_card_id and r.currency=upper(coalesce(p_currency,''))
      and not coalesce((a->>'archived')::boolean,false)
$$;
revoke all on function public.mora_route_account(uuid,text,jsonb) from public,anon,authenticated;

create or replace function public.mora_capture_reason(p_amount text, p_currency text, p_merchant text,
  p_account jsonb, p_card_unlinked boolean) returns text
language sql immutable set search_path = '' as $$
  select case when p_card_unlinked then 'Новая карта или валюта: выберите счёт'
    when public.mora_parse_payment_amount(p_amount) is null then 'Не получена положительная сумма'
    when coalesce(btrim(p_merchant),'') = '' then 'Не получено название продавца'
    when coalesce(p_currency,'') = '' then 'Не получена валюта покупки'
    when p_account is null or coalesce((p_account->>'archived')::boolean,false) then 'Счет недоступен'
    when p_account->>'currency' <> p_currency then 'Валюта покупки отличается от валюты счета' else null end
$$;
revoke all on function public.mora_capture_reason(text,text,text,jsonb,boolean) from public,anon,authenticated;

-- Waiting purchases of a card follow its current links: a linked pair moves to its
-- account, an unlinked one keeps waiting for the user.
create function public.mora_reroute_card(p_card_id uuid, p_snapshot jsonb) returns integer
language plpgsql set search_path = '' as $$
declare c public.mora_captures; target uuid; account jsonb; moved integer := 0;
begin
  for c in select * from public.mora_captures where card_id=p_card_id and state='pending' for update loop
    target := public.mora_route_account(p_card_id, c.currency, p_snapshot);
    select a into account from jsonb_array_elements(p_snapshot->'accounts') a
      where (a->>'id')::uuid=coalesce(target, c.account_id);
    update public.mora_captures set account_id=coalesce(target, c.account_id),
      reason=public.mora_capture_reason(c.amount_text, c.currency, c.merchant, account, target is null and c.currency<>'')
      where id=c.id;
    moved := moved + 1;
  end loop;
  return moved;
end $$;
revoke all on function public.mora_reroute_card(uuid,jsonb) from public,anon,authenticated;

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
revoke all on function public.mora_capture_payment_from_source(text,uuid,text,text,text,timestamptz,text,text) from public,anon,authenticated;
grant execute on function public.mora_capture_payment_from_source(text,uuid,text,text,text,timestamptz,text,text) to anon,authenticated;

-- A Wallet notification whose card and currency are linked is booked like the other
-- automations; otherwise it waits until the user links the pair.
create or replace function public.mora_capture_wallet_review(p_token text, p_event_id uuid, p_amount text, p_currency text,
  p_merchant text, p_occurred_at timestamptz, p_card text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare result jsonb; current public.mora_captures; account jsonb; linked boolean; v_currency text;
begin
  if length(coalesce(p_merchant,'')) > 300 then raise exception 'Invalid payment input'; end if;
  v_currency := coalesce(nullif(upper(trim(coalesce(p_currency,''))),''), public.mora_parse_payment_currency(trim(coalesce(p_amount,''))), '');
  select public.mora_route_account(w.id, v_currency, h.snapshot) is not null into linked
    from public.mora_wallet_cards w
    join public.mora_phone_tokens t on t.id=w.phone_token_id
    join public.mora_households h on h.id=w.household_id
    where t.token_hash=extensions.digest(coalesce(p_token,''),'sha256') and t.revoked_at is null
      and w.card_key=lower(public.mora_normalize_card(p_card));
  if coalesce(linked,false) then
    return public.mora_capture_payment_from_source(p_token, p_event_id, p_amount, p_currency, p_merchant, p_occurred_at, p_card, 'wallet_notification');
  end if;
  result := public.mora_capture_payment_from_source(p_token, p_event_id, p_amount, p_currency, '', p_occurred_at, p_card, 'wallet_notification');
  if (result->>'duplicate')::boolean then return result; end if;
  if result->>'state' is distinct from 'pending' then raise exception 'Expected a pending Wallet capture'; end if;
  select * into current from public.mora_captures where id=(result->>'id')::uuid;
  select a into account from public.mora_households h, jsonb_array_elements(h.snapshot->'accounts') a
    where h.id=current.household_id and (a->>'id')::uuid=current.account_id;
  update public.mora_captures set merchant=trim(coalesce(p_merchant,'')), wallet_notification=true,
    reason=coalesce(case when current.reason='Не определена карта оплаты: выберите счёт' then current.reason end,
      public.mora_capture_reason(current.amount_text, current.currency, trim(coalesce(p_merchant,'')), account, current.card_id is not null and current.currency<>''))
    where id=current.id returning * into current;
  return (result - 'reason') || jsonb_build_object('state',current.state,'duplicate',current.state='duplicate');
end $$;
revoke all on function public.mora_capture_wallet_review(text,uuid,text,text,text,timestamptz,text) from public, anon, authenticated;
grant execute on function public.mora_capture_wallet_review(text,uuid,text,text,text,timestamptz,text) to anon, authenticated;

create or replace function public.mora_list_pending(p_household_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare snap jsonb;
begin
  perform public.mora_require_member(p_household_id);
  select snapshot into snap from public.mora_households where id=p_household_id;
  return (select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'merchant',c.merchant,'amount',c.amount_text,'currency',c.currency,
    'account_id',case when c.wallet_notification then '00000000-0000-0000-0000-000000000000'::uuid else c.account_id end,
    'review_account_id',case when c.wallet_notification then c.account_id end,
    'event_id',case when c.wallet_notification then c.event_id end,
    'wallet_notification',c.wallet_notification,
    'source',c.capture_source,
    'date',to_char(c.occurred_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"'),
    'reason',case when c.wallet_notification and c.merchant='' then 'Wallet не передал продавца'
      when c.wallet_notification and c.reason is null then 'Проверьте покупку из уведомления Wallet' else c.reason end,
    'label',t.label,'card_id',c.card_id,'card',w.card,'token_id',c.phone_token_id,
    'card_required',t.require_card,
    'card_linked',case when c.card_id is null then null else public.mora_route_account(c.card_id, c.currency, snap) is not null end)
    order by c.created_at desc),'[]'::jsonb)
    from public.mora_captures c join public.mora_phone_tokens t on t.id=c.phone_token_id
    left join public.mora_wallet_cards w on w.id=c.card_id
    where c.household_id=p_household_id and c.state='pending');
end $$;
revoke all on function public.mora_list_pending(uuid) from public, anon, authenticated;
grant execute on function public.mora_list_pending(uuid) to authenticated;

-- Cards with their links per currency. account_id and account_ids stay empty for
-- installed older clients, which then show the card as not set up.
create or replace function public.mora_list_wallet_cards(p_household_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.mora_require_member(p_household_id);
  return (select coalesce(jsonb_agg(jsonb_build_object('id',w.id,'card',w.card,'account_id',null,'account_ids','[]'::jsonb,
    'routes',(select coalesce(jsonb_agg(jsonb_build_object('currency',r.currency,'account_id',r.account_id) order by r.currency),'[]'::jsonb)
      from public.mora_wallet_routes r where r.card_id=w.id),
    'token_id',t.id,'label',t.label,'default_account_id',t.account_id,
    'last_seen',to_char(w.last_seen_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"'),
    'pending_count',(select count(*) from public.mora_captures c where c.card_id=w.id and c.state='pending'))
    order by t.label, w.card),'[]'::jsonb)
    from public.mora_wallet_cards w join public.mora_phone_tokens t on t.id=w.phone_token_id
    where w.household_id=p_household_id and t.revoked_at is null);
end $$;
revoke all on function public.mora_list_wallet_cards(uuid) from public, anon, authenticated;
grant execute on function public.mora_list_wallet_cards(uuid) to authenticated;

-- Link (or with a null account, unlink) one card label and currency. The card is
-- created for the phone key when the server has not seen this label yet, so a bank
-- message can be routed before it is sent.
create function public.mora_set_wallet_route(p_household_id uuid, p_card_id uuid, p_token_id uuid, p_card text,
  p_currency text, p_account_id uuid) returns uuid
language plpgsql security definer set search_path = '' as $$
declare snap jsonb; w public.mora_wallet_cards; t public.mora_phone_tokens; v_card text; account jsonb; v_currency text;
begin
  perform public.mora_require_member(p_household_id);
  select snapshot into snap from public.mora_households where id=p_household_id for update;
  v_currency := upper(trim(coalesce(p_currency,'')));
  if v_currency !~ '^[A-Z]{3}$' then raise exception 'Choose the purchase currency'; end if;
  if p_card_id is not null then
    select * into w from public.mora_wallet_cards where id=p_card_id and household_id=p_household_id for update;
  else
    select * into t from public.mora_phone_tokens where id=p_token_id and household_id=p_household_id and revoked_at is null;
    v_card := public.mora_normalize_card(p_card);
    if t.id is null or v_card is null then raise exception 'Wallet card missing'; end if;
    select * into w from public.mora_wallet_cards where phone_token_id=t.id and card_key=lower(v_card) for update;
    if w.id is null then
      if (select count(*) from public.mora_wallet_cards where phone_token_id=t.id) >= 50 then
        raise exception 'Too many Wallet cards for this phone key' using errcode = '54000';
      end if;
      insert into public.mora_wallet_cards(household_id, phone_token_id, card_key, card)
        values (p_household_id, t.id, lower(v_card), v_card) returning * into w;
    end if;
  end if;
  if w.id is null then raise exception 'Wallet card missing'; end if;
  if p_account_id is null then
    delete from public.mora_wallet_routes where card_id=w.id and currency=v_currency;
  else
    select a into account from jsonb_array_elements(snap->'accounts') a where (a->>'id')::uuid=p_account_id;
    if account is null or coalesce((account->>'archived')::boolean,false) then raise exception 'Select an active shared account'; end if;
    insert into public.mora_wallet_routes(card_id, currency, account_id) values (w.id, v_currency, p_account_id)
      on conflict (card_id, currency) do update set account_id=excluded.account_id;
  end if;
  perform public.mora_reroute_card(w.id, snap);
  return w.id;
end $$;
revoke all on function public.mora_set_wallet_route(uuid,uuid,uuid,text,text,uuid) from public, anon, authenticated;
grant execute on function public.mora_set_wallet_route(uuid,uuid,uuid,text,text,uuid) to authenticated;

-- Older clients link a whole card: the account takes its own currency and the
-- currencies of the card's waiting purchases. A null account removes every link.
create or replace function public.mora_link_wallet_card(p_household_id uuid, p_card_id uuid, p_account_id uuid) returns integer
language plpgsql security definer set search_path = '' as $$
declare snap jsonb; w public.mora_wallet_cards; account jsonb;
begin
  perform public.mora_require_member(p_household_id);
  select snapshot into snap from public.mora_households where id=p_household_id for update;
  select * into w from public.mora_wallet_cards where id=p_card_id and household_id=p_household_id for update;
  if w.id is null then raise exception 'Wallet card missing'; end if;
  if p_account_id is null then
    delete from public.mora_wallet_routes where card_id=w.id;
  else
    select a into account from jsonb_array_elements(snap->'accounts') a where (a->>'id')::uuid=p_account_id;
    if account is null or coalesce((account->>'archived')::boolean,false) then raise exception 'Select an active shared account'; end if;
    insert into public.mora_wallet_routes(card_id, currency, account_id)
      select w.id, x, p_account_id from (
        select account->>'currency' x
        union select distinct c.currency from public.mora_captures c where c.card_id=w.id and c.state='pending' and c.currency ~ '^[A-Z]{3}$'
      ) currencies
      where x ~ '^[A-Z]{3}$' and public.mora_route_account(w.id, x, snap) is null
      on conflict (card_id, currency) do update set account_id=excluded.account_id;
  end if;
  return public.mora_reroute_card(w.id, snap);
end $$;
revoke all on function public.mora_link_wallet_card(uuid,uuid,uuid) from public, anon, authenticated;
grant execute on function public.mora_link_wallet_card(uuid,uuid,uuid) to authenticated;

-- Each card of a new phone key gets its account for that account's currency.
create or replace function public.mora_create_wallet_setup(p_household_id uuid, p_label text, p_cards jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare snap jsonb; entry jsonb; account jsonb; name text; issued jsonb; token_id uuid; card_id uuid;
begin
  perform public.mora_require_member(p_household_id);
  select snapshot into snap from public.mora_households where id=p_household_id for update;
  if jsonb_typeof(p_cards) is distinct from 'array' then raise exception 'Select Wallet cards and accounts'; end if;
  if jsonb_array_length(p_cards) not between 1 and 50 then raise exception 'Select 1 to 50 Wallet cards'; end if;
  for entry in select * from jsonb_array_elements(p_cards) loop
    if jsonb_typeof(entry->'card') is distinct from 'string' or length(entry->>'card')>200
      or public.mora_normalize_card(entry->>'card') is null then raise exception 'Enter the card name from Wallet'; end if;
    select a into account from jsonb_array_elements(snap->'accounts') a
      where (a->>'id')::uuid=(entry->>'account_id')::uuid;
    if account is null or coalesce((account->>'archived')::boolean,false) then raise exception 'Select an active shared account'; end if;
  end loop;
  if exists(select 1 from jsonb_array_elements(p_cards) e group by lower(public.mora_normalize_card(e->>'card')) having count(*)>1) then
    raise exception 'Wallet card names must be unique';
  end if;
  issued := public.mora_create_phone_token(p_household_id, (p_cards->0->>'account_id')::uuid, p_label);
  token_id := (issued->>'id')::uuid;
  update public.mora_phone_tokens set require_card=true where id=token_id;
  for entry in select * from jsonb_array_elements(p_cards) loop
    name := public.mora_normalize_card(entry->>'card');
    select a into account from jsonb_array_elements(snap->'accounts') a where (a->>'id')::uuid=(entry->>'account_id')::uuid;
    insert into public.mora_wallet_cards(household_id,phone_token_id,card_key,card)
      values(p_household_id,token_id,lower(name),name) returning id into card_id;
    insert into public.mora_wallet_routes(card_id, currency, account_id) values (card_id, account->>'currency', (account->>'id')::uuid);
  end loop;
  return issued;
end $$;
revoke all on function public.mora_create_wallet_setup(uuid,text,jsonb) from public, anon, authenticated;
grant execute on function public.mora_create_wallet_setup(uuid,text,jsonb) to authenticated;

-- The first review of an unlinked pair remembers the reviewed account for it,
-- in the same transaction and household lock as booking.
create or replace function public.mora_review_capture(p_household_id uuid, p_capture_id uuid, p_transaction jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.mora_captures; snap jsonb; tx jsonb; account jsonb; destination jsonb; category jsonb;
  amount numeric; credited numeric; occurred timestamptz; conversion jsonb;
  original numeric; rate numeric; fee numeric; decimals integer; v_currency text;
begin
  perform public.mora_require_member(p_household_id);
  select snapshot into snap from public.mora_households where id=p_household_id for update;
  select * into c from public.mora_captures where id=p_capture_id and household_id=p_household_id for update;
  if c.id is null then raise exception 'Capture missing'; end if;
  if c.state in ('recorded','duplicate') then return public.mora_envelope(p_household_id); end if;
  if c.state<>'pending' then raise exception 'Capture no longer pending'; end if;
  if jsonb_typeof(p_transaction) is distinct from 'object' or octet_length(p_transaction::text)>64000 then
    raise exception 'Invalid transaction';
  end if;
  tx := p_transaction;
  if exists(select 1 from jsonb_object_keys(tx) k where k <> all(array[
    'id','date','merchant','amount','accountID','kind','note','tags','categoryID',
    'destinationAccountID','destinationAmount','externalID','conversion','sameCurrencyFee'])) then raise exception 'Unsupported transaction fields'; end if;
  if tx->>'kind' not in ('expense','income','transfer') or tx->>'kind' is null
    or jsonb_typeof(tx->'amount') is distinct from 'number'
    or jsonb_typeof(tx->'merchant') is distinct from 'string' or length(trim(tx->>'merchant')) not between 1 and 2000
    or jsonb_typeof(tx->'note') is distinct from 'string' or length(tx->>'note')>10000
    or jsonb_typeof(tx->'tags') is distinct from 'array'
    or jsonb_typeof(tx->'date') is distinct from 'string' then raise exception 'Invalid transaction fields'; end if;
  if jsonb_array_length(tx->'tags')>100 or exists(select 1 from jsonb_array_elements(tx->'tags') tag
    where jsonb_typeof(tag)<>'string' or length(tag#>>'{}')>100) then raise exception 'Invalid tags'; end if;
  amount := (tx->>'amount')::numeric;
  occurred := (tx->>'date')::timestamptz;
  if amount=0 or abs(amount)>999999999999 or not isfinite(occurred)
    or (tx->>'kind'='income' and amount<0) or (tx->>'kind'<>'income' and amount>0) then raise exception 'Invalid amount or date'; end if;
  select a into account from jsonb_array_elements(snap->'accounts') a where (a->>'id')::uuid=(tx->>'accountID')::uuid;
  if account is null or coalesce((account->>'archived')::boolean,false) then raise exception 'Account missing or archived'; end if;
  if tx->>'kind'='expense' and nullif(tx->>'categoryID','') is null and c.category_id is not null then
    select cat into category from jsonb_array_elements(snap->'categories') cat
      where (cat->>'id')::uuid=c.category_id and cat->>'kind'='expense';
    if category is not null then tx := tx || jsonb_build_object('categoryID', category->>'id'); end if;
    category := null;
  end if;
  if nullif(btrim(c.note),'') is not null and position(c.note in tx->>'note') = 0 then
    tx := jsonb_set(tx, '{note}', to_jsonb(left(concat_ws(' · ', c.note, nullif(tx->>'note','')), 10000)));
  end if;
  if nullif(tx->>'categoryID','') is not null then
    select cat into category from jsonb_array_elements(snap->'categories') cat where (cat->>'id')::uuid=(tx->>'categoryID')::uuid;
    if category is null or category->>'kind'<>tx->>'kind' or tx->>'kind'='transfer' then raise exception 'Invalid category'; end if;
  end if;
  if tx->>'kind'='transfer' then
    select a into destination from jsonb_array_elements(snap->'accounts') a where (a->>'id')::uuid=(tx->>'destinationAccountID')::uuid;
    if destination is null or destination->>'id'=account->>'id' or coalesce((destination->>'archived')::boolean,false)
      or jsonb_typeof(tx->'destinationAmount') is distinct from 'number' then raise exception 'Invalid transfer destination'; end if;
    credited := (tx->>'destinationAmount')::numeric;
    if credited<=0 or (destination->>'currency'=account->>'currency' and credited<>-amount) then raise exception 'Invalid transfer amount'; end if;
  elsif tx->>'destinationAccountID' is not null or tx->>'destinationAmount' is not null then
    raise exception 'Unexpected transfer fields';
  end if;
  conversion := tx->'conversion';
  if conversion is not null and conversion<>'null'::jsonb then
    if tx->>'kind'='transfer' or jsonb_typeof(conversion) is distinct from 'object'
      or conversion->>'accountCurrency' is distinct from account->>'currency'
      or coalesce(conversion->>'originalCurrency','') !~ '^[A-Z]{3}$'
      or conversion->>'originalCurrency'=account->>'currency'
      or jsonb_typeof(conversion->'originalAmount') is distinct from 'number'
      or jsonb_typeof(conversion->'rate') is distinct from 'number'
      or coalesce(conversion->>'provider','') not in ('Visa','Manual')
      or conversion->>'date' is null then raise exception 'Invalid conversion'; end if;
    original := (conversion->>'originalAmount')::numeric;
    rate := (conversion->>'rate')::numeric;
    fee := coalesce((conversion->>'bankFeePercent')::numeric,0);
    if original*amount<=0 or rate<=0 or fee<0 or fee>100 or (original>0 and fee<>0)
      or not isfinite((conversion->>'date')::timestamptz) then raise exception 'Invalid conversion values'; end if;
    decimals := public.mora_currency_decimals(account->>'currency');
    if round(original*rate*(1+fee/100),decimals)<>amount then raise exception 'Converted amount differs'; end if;
  end if;
  if tx ? 'sameCurrencyFee' and tx->'sameCurrencyFee' <> 'null'::jsonb then
    if tx->>'kind' <> 'expense' or (conversion is not null and conversion <> 'null'::jsonb)
      or jsonb_typeof(tx->'sameCurrencyFee') is distinct from 'object'
      or jsonb_typeof(tx->'sameCurrencyFee'->'originalAmount') is distinct from 'number'
      or jsonb_typeof(tx->'sameCurrencyFee'->'percent') is distinct from 'number'
      or (tx->'sameCurrencyFee' ? 'roundingAdjustment' and coalesce((tx->'sameCurrencyFee'->>'roundingAdjustment')::numeric, 0) <> 0)
      then raise exception 'Invalid purchase fee'; end if;
    original := (tx->'sameCurrencyFee'->>'originalAmount')::numeric;
    fee := (tx->'sameCurrencyFee'->>'percent')::numeric;
    decimals := public.mora_currency_decimals(account->>'currency');
    if original >= 0 or fee <= 0 or fee > 100 or round(original*(1+fee/100),decimals) <> amount
      then raise exception 'Purchase fee differs from amount'; end if;
  end if;
  if exists(select 1 from jsonb_array_elements(snap->'transactions') t
    where (t->>'id')::uuid=c.id or t->>'externalID'='wallet:'||c.id::text) then raise exception 'Wallet transaction already exists'; end if;
  tx := tx || jsonb_build_object('id',upper(c.id::text),'externalID','wallet:'||c.id::text,
                                'accountID',upper((tx->>'accountID')::uuid::text));
  snap := jsonb_set(snap,'{transactions}',(snap->'transactions')||jsonb_build_array(tx));
  perform public.mora_validate_snapshot(snap);
  -- Remember the reviewed account for this card and purchase currency when the pair
  -- had none. Other waiting purchases of the pair follow it.
  if c.card_id is not null and tx->>'kind'='expense' then
    v_currency := coalesce(nullif(c.currency,''), conversion->>'originalCurrency', account->>'currency');
    if v_currency ~ '^[A-Z]{3}$' and public.mora_route_account(c.card_id, v_currency, snap) is null then
      insert into public.mora_wallet_routes(card_id, currency, account_id) values (c.card_id, v_currency, (account->>'id')::uuid)
        on conflict (card_id, currency) do update set account_id=excluded.account_id;
      perform public.mora_reroute_card(c.card_id, snap);
    end if;
  end if;
  update public.mora_captures set state='recorded',transaction_id=c.id,reason=null where id=c.id;
  update public.mora_households set snapshot=snap,version=version+1,updated_at=now() where id=p_household_id;
  return public.mora_envelope(p_household_id);
end $$;
revoke all on function public.mora_review_capture(uuid,uuid,jsonb) from public, anon, authenticated;
grant execute on function public.mora_review_capture(uuid,uuid,jsonb) to authenticated;

-- Waiting purchases follow the converted links and get the new wording.
do $$ declare w record; begin
  for w in select c.id, h.snapshot from public.mora_wallet_cards c join public.mora_households h on h.id=c.household_id
    where exists(select 1 from public.mora_captures p where p.card_id=c.id and p.state='pending') loop
    perform public.mora_reroute_card(w.id, w.snapshot);
  end loop;
end $$;
commit;
notify pgrst, 'reload schema';
