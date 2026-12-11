begin;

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
  -- Wallet sends taps without a usable amount: card-only taps, deferred
  -- authorizations and transit taps priced later. They are never purchases
  -- to review, so keep them out of the inbox (the phone journal keeps them),
  -- but validate the caller and event first.
  if p_source in ('legacy','wallet_transaction','wallet_notification')
    and public.mora_parse_payment_amount(p_amount) is null then
    return jsonb_build_object('state','skipped','duplicate',false);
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
  result := public.mora_capture_payment_from_source(p_token, p_event_id, p_amount, p_currency,
    case when btrim(coalesce(p_amount,''))='' and btrim(coalesce(p_currency,''))='' then p_merchant else '' end,
    p_occurred_at, p_card, 'wallet_notification');
  if (result->>'duplicate')::boolean or result->>'state'='skipped' then return result; end if;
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

-- Keep existing records, but take Wallet entries without a positive amount out of review.
update public.mora_captures set state='dismissed'
  where state='pending' and capture_source in ('legacy','wallet_transaction','wallet_notification')
    and public.mora_parse_payment_amount(amount_text) is null;

commit;
notify pgrst, 'reload schema';
