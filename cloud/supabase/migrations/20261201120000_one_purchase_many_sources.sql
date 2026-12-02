begin;

-- One purchase reaches Mora from up to four automations on one iPhone: Wallet
-- Transaction, Wallet Notification, a bank SMS and a bank-app notification. Each
-- arrives with its own card label, so each label is a separate Wallet card row.
--
-- Until now a capture was only matched against expenses already booked. Two
-- captures of one purchase that both still waited (a new card plus a Wallet
-- notification, for example) both stayed in review. Now:
--   * a pending capture is also matched against a pending capture from another
--     automation; one of them becomes the duplicate of the other (`duplicate_of`).
--     A capture that can be booked wins over one that waits for the user, then the
--     earlier one wins. Booking or dismissing the survivor resolves its duplicates.
--   * a Wallet notification whose card is linked to an account is booked like any
--     other capture instead of always waiting for review.
--   * mora_configure_wallet_card creates or links a card label in one step, with its
--     accounts in other currencies, so a bank message can be routed before it is sent.

alter table public.mora_captures add column duplicate_of uuid;
create index mora_captures_duplicate_of on public.mora_captures(duplicate_of) where duplicate_of is not null;

-- Card descriptors abbreviate names: "WHOLEFDS USQ 101" is "Whole Foods Market".
-- A shared five-letter start is accepted in addition to the earlier rules; price,
-- currency, phone, time and a single candidate must match as well.
create or replace function public.mora_merchant_names_match(a text, b text) returns boolean
language sql immutable set search_path = '' as $$
  select x<>'' and y<>'' and (x=y
    or (least(length(x),length(y))>=3 and (position(x in y)>0 or position(y in x)>0))
    or (least(length(x),length(y))>=5 and left(x,5)=left(y,5) and left(x,5) ~ '[[:alpha:]]{3}')
    or exists(select 1 from regexp_split_to_table(lower(a),'[^[:alnum:]]+') w1
              join regexp_split_to_table(lower(b),'[^[:alnum:]]+') w2 on w1=w2
              where length(w1)>=4 and w1 ~ '[[:alpha:]]'))
  from (select regexp_replace(lower(coalesce(a,'')),'[^[:alnum:]]','','g') x,
               regexp_replace(lower(coalesce(b,'')),'[^[:alnum:]]','','g') y) n
$$;
revoke all on function public.mora_merchant_names_match(text,text) from public,anon,authenticated;

-- Two captures come from different automations. A bank message of unknown
-- channel is the same automation family as an SMS or a bank-app notification.
create function public.mora_capture_sources_differ(a public.mora_captures, b public.mora_captures) returns boolean
language sql immutable set search_path = '' as $$
  select a.wallet_notification<>b.wallet_notification or
    (a.capture_source<>b.capture_source and a.capture_source<>'legacy' and b.capture_source<>'legacy'
     and not (a.capture_source='bank_message' and b.capture_source like 'bank_%')
     and not (b.capture_source='bank_message' and a.capture_source like 'bank_%'))
$$;
revoke all on function public.mora_capture_sources_differ(public.mora_captures,public.mora_captures) from public,anon,authenticated;

-- Can be booked without the user: a known card, amount, merchant and an active
-- account, possibly in another currency (the app converts it).
create function public.mora_capture_ready(c public.mora_captures) returns boolean
language sql immutable set search_path = '' as $$
  select c.reason is null or c.reason='Валюта покупки отличается от валюты счета'
$$;
revoke all on function public.mora_capture_ready(public.mora_captures) from public,anon,authenticated;

-- A booked expense: as before, plus a ten-minute window for another automation
-- (an SMS can arrive minutes after the Wallet tap).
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
revoke all on function public.mora_wallet_duplicate_transaction(public.mora_captures,jsonb) from public,anon,authenticated;

-- The single pending capture of the same purchase from another automation.
create function public.mora_pending_sibling(c public.mora_captures) returns public.mora_captures
language sql stable set search_path = '' as $$
  select case when count(*)=1 then (array_agg(o))[1] end
  from public.mora_captures o
  where c.state='pending' and o.state='pending' and o.id<>c.id
    and o.household_id=c.household_id and o.phone_token_id=c.phone_token_id
    and public.mora_capture_sources_differ(o,c)
    and public.mora_parse_payment_amount(c.amount_text)>0
    and public.mora_parse_payment_amount(o.amount_text)=public.mora_parse_payment_amount(c.amount_text)
    and c.currency<>'' and o.currency=c.currency
    and abs(extract(epoch from (o.occurred_at-c.occurred_at)))<=600
    and public.mora_merchant_names_match(public.mora_merchant_identity(o.merchant),public.mora_merchant_identity(c.merchant))
$$;
revoke all on function public.mora_pending_sibling(public.mora_captures) from public,anon,authenticated;

create or replace function public.mora_match_wallet_notification() returns trigger
language plpgsql set search_path = '' as $$
declare snap jsonb; matched uuid; sibling public.mora_captures;
begin
  if new.state='pending' and new.phone_token_id is not null then
    select snapshot into snap from public.mora_households where id=new.household_id for update;
    matched := public.mora_wallet_duplicate_transaction(new,snap);
    if matched is not null then
      new.state := 'duplicate'; new.transaction_id := matched; new.reason := null; new.duplicate_of := null;
      return new;
    end if;
    sibling := public.mora_pending_sibling(new);
    if sibling.id is not null then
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
revoke all on function public.mora_match_wallet_notification() from public,anon,authenticated;

-- Booking the survivor gives its duplicates the transaction; dismissing it dismisses them.
create function public.mora_resolve_capture_duplicates() returns trigger
language plpgsql set search_path = '' as $$
begin
  -- The survivor itself may later turn out to duplicate a booked expense.
  if new.state in ('recorded','duplicate') and new.transaction_id is not null then
    update public.mora_captures set transaction_id=new.transaction_id
      where duplicate_of=new.id and state='duplicate' and transaction_id is distinct from new.transaction_id;
  elsif new.state='dismissed' then
    update public.mora_captures set state='dismissed' where duplicate_of=new.id and state='duplicate';
  end if;
  return null;
end $$;
revoke all on function public.mora_resolve_capture_duplicates() from public,anon,authenticated;
create trigger mora_resolve_capture_duplicates after update of state, transaction_id on public.mora_captures
  for each row when (new.state is distinct from old.state or new.transaction_id is distinct from old.transaction_id)
  execute function public.mora_resolve_capture_duplicates();

-- Journals only show duplicates already tied to a booked expense.
create or replace function public.mora_list_capture_duplicates(p_household_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.mora_require_member(p_household_id);
  return (select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'event_id',c.event_id,
    'transaction_id',c.transaction_id,'merchant',c.merchant,
    'date',to_char(c.occurred_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"')) order by c.created_at desc),'[]'::jsonb)
    from public.mora_captures c where c.household_id=p_household_id
      and c.state='duplicate' and c.transaction_id is not null and c.created_at>=now()-interval '14 days');
end $$;
revoke all on function public.mora_list_capture_duplicates(uuid) from public,anon,authenticated;
grant execute on function public.mora_list_capture_duplicates(uuid) to authenticated;

-- A Wallet notification of a linked card is booked like the other automations.
-- An unknown card keeps the earlier path: it waits until the user links the card.
create or replace function public.mora_capture_wallet_review(p_token text, p_event_id uuid, p_amount text, p_currency text,
  p_merchant text, p_occurred_at timestamptz, p_card text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare result jsonb; current public.mora_captures; account jsonb; linked boolean;
begin
  if length(coalesce(p_merchant,'')) > 300 then raise exception 'Invalid payment input'; end if;
  select w.account_id is not null into linked from public.mora_wallet_cards w
    join public.mora_phone_tokens t on t.id=w.phone_token_id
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
      public.mora_capture_reason(current.amount_text, current.currency, trim(coalesce(p_merchant,'')), account, current.card_id is not null))
    where id=current.id returning * into current;
  return (result - 'reason') || jsonb_build_object('state',current.state,'duplicate',current.state='duplicate');
end $$;
revoke all on function public.mora_capture_wallet_review(text,uuid,text,text,text,timestamptz,text) from public, anon, authenticated;
grant execute on function public.mora_capture_wallet_review(text,uuid,text,text,text,timestamptz,text) to anon, authenticated;

-- Notifications now carry their real reason; older clients still see an unavailable
-- account and review them by hand, newer ones book a linked card automatically.
create or replace function public.mora_list_pending(p_household_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.mora_require_member(p_household_id);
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
    'card_required',t.require_card,'card_linked',case when c.card_id is null then null else w.account_id is not null end)
    order by c.created_at desc),'[]'::jsonb)
    from public.mora_captures c join public.mora_phone_tokens t on t.id=c.phone_token_id
    left join public.mora_wallet_cards w on w.id=c.card_id
    where c.household_id=p_household_id and c.state='pending');
end $$;
revoke all on function public.mora_list_pending(uuid) from public, anon, authenticated;
grant execute on function public.mora_list_pending(uuid) to authenticated;

-- Create (by phone key and label) or pick a card, set its main account and its
-- accounts in other currencies in one transaction. Waiting purchases are routed again.
create function public.mora_configure_wallet_card(p_household_id uuid, p_card_id uuid, p_token_id uuid, p_card text,
  p_account_id uuid, p_account_ids uuid[]) returns uuid
language plpgsql security definer set search_path = '' as $$
declare w public.mora_wallet_cards; t public.mora_phone_tokens; v_card text;
begin
  perform public.mora_require_member(p_household_id);
  perform 1 from public.mora_households where id=p_household_id for update;
  if p_account_id is null then raise exception 'Choose the main account of the card'; end if;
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
  perform public.mora_link_wallet_card(p_household_id, w.id, p_account_id);
  perform public.mora_set_wallet_card_accounts(p_household_id, w.id, coalesce(p_account_ids,'{}'::uuid[]));
  return w.id;
end $$;
revoke all on function public.mora_configure_wallet_card(uuid,uuid,uuid,text,uuid,uuid[]) from public, anon, authenticated;
grant execute on function public.mora_configure_wallet_card(uuid,uuid,uuid,text,uuid,uuid[]) to authenticated;

-- Waiting notifications of already linked cards get their real reason, then every
-- waiting capture is matched again (booked expenses first, then each other).
update public.mora_captures c set reason=public.mora_capture_reason(c.amount_text, c.currency, c.merchant,
    (select a from public.mora_households h, jsonb_array_elements(h.snapshot->'accounts') a
      where h.id=c.household_id and (a->>'id')::uuid=c.account_id), false)
  where c.state='pending' and c.wallet_notification and c.merchant<>''
    and exists(select 1 from public.mora_wallet_cards w where w.id=c.card_id and w.account_id is not null);
update public.mora_captures set merchant=merchant where state='pending' and phone_token_id is not null;
commit;
notify pgrst, 'reload schema';
