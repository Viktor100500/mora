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

-- No historical financial data is changed by this migration.
commit;
