import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { randomUUID } from 'node:crypto';
import { spawn, execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { initdb, postgres } from '@embedded-postgres/darwin-arm64';
import pg from 'pg';

// Disposable PostgreSQL on a private Unix socket. No network listener, no real data.
const here = path.dirname(fileURLToPath(import.meta.url));
const native = path.dirname(path.dirname(postgres));
for (const {source, target} of JSON.parse(await fs.readFile(path.join(native, 'pg-symlinks.json'), 'utf8'))) {
  const sourcePath = path.resolve(native, '..', source);
  const targetPath = path.resolve(native, '..', target);
  assert(sourcePath.startsWith(native + path.sep) && targetPath.startsWith(native + path.sep));
  try { await fs.symlink(path.relative(path.dirname(targetPath), sourcePath), targetPath); }
  catch (error) { if (error.code !== 'EEXIST') throw error; }
}
const runtime = await fs.mkdtemp('/private/tmp/mora-pg-');
const data = path.join(runtime, 'data');
let server; const clients = [];
const uuid = () => randomUUID();
const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
async function connect(userID, role = 'authenticated') {
  const client = new pg.Client({host: runtime, user: 'postgres', database: 'postgres'});
  await client.connect(); clients.push(client);
  if (role) await client.query(`set role ${role}`);
  if (userID) await client.query("select set_config('request.jwt.claim.sub',$1,false)",[userID]);
  return client;
}
async function rpc(client, name, values = []) {
  const args = values.map((_,i) => '$' + (i+1)).join(',');
  return (await client.query(`select public.${name}(${args}) as value`,values)).rows[0].value;
}
async function denied(action, expectedCode = '42501') {
  await assert.rejects(action, error => error.code === expectedCode);
}
let checks = 0;
async function check(name, action) { await action(); checks++; console.log('PASS ' + name); }
try {
  execFileSync(initdb,['-D',data,'-U','postgres','--auth=trust','--encoding=UTF8','--locale=C'],{stdio:'pipe'});
  server = spawn(postgres,['-D',data,'-k',runtime,'-c',"listen_addresses=",'-c','fsync=off'],{stdio:['ignore','ignore','pipe']});
  let serverErrors = ''; server.stderr.on('data', chunk => { serverErrors += chunk; });
  for (let i=0;i<50;i++) {
    try { await fs.access(path.join(runtime,'.s.PGSQL.5432')); break; }
    catch { if (server.exitCode !== null) throw new Error(serverErrors); await pause(100); }
  }
  const admin = await connect(null,null);
  await admin.query(`create role anon nologin; create role authenticated nologin;
    create role service_role nologin; create schema vault; create table vault.decrypted_secrets(name text, decrypted_secret text);
    create schema auth; create table auth.users(id uuid primary key);
    create function auth.uid() returns uuid language sql stable as
      $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;
    grant usage on schema auth to anon,authenticated;
    grant execute on function auth.uid() to anon,authenticated;`);
  const ownerID=uuid(), memberID=uuid(), outsiderID=uuid();
  await admin.query('insert into auth.users values ($1),($2),($3)',[ownerID,memberID,outsiderID]);
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/202610120001_mora_cloud.sql'),'utf8'));
  const owner=await connect(ownerID), member=await connect(memberID), outsider=await connect(outsiderID), anon=await connect(null,'anon');
  const accountID=uuid().toUpperCase(), categoryID=uuid().toUpperCase();
  const snapshot={schemaVersion:4, accounts:[{id:accountID,name:'Shared test account',currency:'USD',kind:'checking',openingBalance:0,color:'green',archived:false}],
    categories:[{id:categoryID,name:'Cafe',icon:'cup.and.saucer',color:'orange',kind:'expense'}],transactions:[],budgets:[],goals:[],recurring:[],
    rules:[{id:uuid().toUpperCase(),keyword:'cafe',categoryID}],imports:[],preferences:{baseCurrency:'USD',rates:{USD:1},appearance:'system',automaticRates:true,showBudgets:false,showGoals:false,showRecurring:false,aiAgent:'chatgpt'}};
  let household=await rpc(owner,'mora_create_household',['Test household',snapshot]);
  const h=household.household_id;
  await check('non-members cannot read household or database tables',async()=>{
    await denied(()=>rpc(outsider,'mora_get_household',[h]));
    await denied(()=>anon.query('select * from public.mora_households'));
    await denied(()=>owner.query('select * from public.mora_phone_tokens'));
    await denied(()=>rpc(owner,'mora_envelope',[h]));
    await denied(()=>rpc(anon,'mora_get_household',[h]));
  });
  let invitation=await rpc(owner,'mora_create_invitation',[h]);
  await check('one-time invitation connects a separate account',async()=>{
    assert.equal((await rpc(member,'mora_join_household',[invitation])).household_id,h);
    await assert.rejects(()=>rpc(outsider,'mora_join_household',[invitation]));
    await denied(()=>rpc(member,'mora_create_invitation',[h]));
  });
  const phone1=await rpc(owner,'mora_create_phone_token',[h,accountID,'Owner iPhone']);
  const phone2=await rpc(member,'mora_create_phone_token',[h,accountID,'Member iPhone']);
  await check('phone tokens are hashed and scoped to their owner',async()=>{
    const stored=(await admin.query('select encode(token_hash,\'hex\') hash from public.mora_phone_tokens where id=$1',[phone1.id])).rows[0].hash;
    assert.notEqual(stored,phone1.token);
    assert.equal((await rpc(member,'mora_list_phone_tokens',[h])).length,1);
    assert.equal(await rpc(member,'mora_revoke_phone_token',[phone1.id]),false);
  });
  const event=uuid(), date='2026-10-12T12:00:00Z';
  const capture=(client,token,id,amount='12.50',currency='USD',merchant='Test cafe')=>rpc(client,'mora_capture_payment',[token,id,amount,currency,merchant,date]);
  await check('two concurrent phones append two payments with exact amounts',async()=>{
    const results=await Promise.all([capture(anon,phone1.token,event),capture(await connect(null,'anon'),phone2.token,uuid(),'0.10')]);
    assert(results.every(r=>r.state==='recorded'));
    household=await rpc(owner,'mora_get_household',[h]);
    assert.equal(household.snapshot.transactions.length,2);
    assert(household.snapshot.transactions.every(t=>t.categoryID===categoryID));
    assert.equal((await admin.query("select sum((t->>'amount')::numeric)::text amount from public.mora_households h,jsonb_array_elements(h.snapshot->'transactions') t where h.id=$1",[h])).rows[0].amount,'-12.60');
  });
  await check('retry with the same event ID never doubles a payment',async()=>{
    const result=await capture(anon,phone1.token,event);
    assert.equal(result.duplicate,true);
    assert.equal((await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length,2);
  });
  await check('stale desktop upload cannot erase a phone payment',async()=>{
    assert.equal(await rpc(owner,'mora_save_household',[h,1,snapshot]),false);
    assert.equal((await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length,2);
  });
  let incomplete, foreign;
  await check('missing amount and a foreign currency go to inbox without changing balances',async()=>{
    incomplete=await capture(anon,phone1.token,uuid(),'','USD');
    foreign=await capture(anon,phone2.token,uuid(),'100','EUR');
    assert.equal(incomplete.state,'pending'); assert.equal(foreign.state,'pending');
    assert.equal((await rpc(owner,'mora_list_pending',[h])).length,2);
    assert.equal((await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length,2);
  });
  await check('inbox resolution is exact and idempotent',async()=>{
    assert.equal(await rpc(member,'mora_resolve_capture',[h,foreign.id,accountID,'108.05','Foreign purchase',false]),true);
    assert.equal(await rpc(member,'mora_resolve_capture',[h,foreign.id,accountID,'108.05','Foreign purchase',false]),false);
    assert.equal(await rpc(owner,'mora_resolve_capture',[h,incomplete.id,accountID,'','',true]),true);
    assert.equal((await rpc(owner,'mora_list_pending',[h])).length,0);
    await denied(()=>rpc(outsider,'mora_resolve_capture',[h,incomplete.id,accountID,'1','Other',false]));
  });
  await check('decimal precision is preserved in server-created transactions',async()=>{
    const result=await capture(anon,phone1.token,uuid(),'123456789012.123456');
    const value=(await admin.query("select t->>'amount' amount from public.mora_households h,jsonb_array_elements(h.snapshot->'transactions') t where h.id=$1 and t->>'externalID'=$2",[h,'wallet:'+result.id])).rows[0].amount;
    assert.equal(value,'-123456789012.123456');
  });
  await check('revoked keys and forged keys cannot write',async()=>{
    assert.equal(await rpc(owner,'mora_revoke_phone_token',[phone1.id]),true);
    await denied(()=>capture(anon,phone1.token,uuid()));
    await denied(()=>capture(anon,'0'.repeat(64),uuid()));
  });
  await check('a member cannot bypass validation or call internal payment helpers',async()=>{
    const latest=await rpc(owner,'mora_get_household',[h]);
    await assert.rejects(()=>rpc(owner,'mora_save_household',[h,latest.version,{...snapshot,changeHistory:{undo:[]}}]));
    await denied(()=>rpc(anon,'mora_append_payment',[h,uuid(),accountID,10,'USD','Fake',date,'Fake']));
    await denied(()=>rpc(outsider,'mora_save_household',[h,latest.version,snapshot]));
  });
  await check('concurrent desktops get exactly one successful compare-and-swap',async()=>{
    const latest=await rpc(owner,'mora_get_household',[h]);
    // Preserve JSON numeric literals rather than round them through JavaScript Number.
    const raw=(await admin.query('select snapshot::text as value from public.mora_households where id=$1',[h])).rows[0].value;
    const r=await Promise.all([rpc(owner,'mora_save_household',[h,latest.version,raw]),rpc(member,'mora_save_household',[h,latest.version,raw])]);
    assert.equal(r.filter(Boolean).length,1);
  });
  // Keep the four-transaction Swift compatibility fixture stable as checks grow.
  const saved=(await admin.query('select snapshot::text as value from public.mora_households where id=$1',[h])).rows[0].value;
  const legacy = await capture(anon,phone2.token,uuid(),'$31.54','');
  const beforeMigration = (await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length;
  const migrations = (await fs.readdir(path.join(here,'../supabase/migrations'))).filter(name => name.endsWith('.sql')).sort();
  // Migrations that add columns are applied once, later, next to the checks that need them.
  for (const migration of migrations.filter(name => name !== '202610120001_mora_cloud.sql' && name < '20261128')) {
    await admin.query(await fs.readFile(path.join(here,'../supabase/migrations',migration),'utf8'));
  }
  await check('formatted amount migration repairs old reasons without posting expenses',async()=>{
    const pending=(await rpc(owner,'mora_list_pending',[h])).find(c => c.id === legacy.id);
    assert.equal(pending.amount,'$31.54');
    assert.equal(pending.currency,'');
    assert.equal(pending.reason,'Не получена валюта покупки');
    assert.equal((await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length,beforeMigration);
    await rpc(owner,'mora_resolve_capture',[h,legacy.id,accountID,'','',true]);
  });
  await check('Wallet currency symbols and valid grouping preserve exact numeric amounts',async()=>{
    for (const [input,expected] of [['$31.54','31.54'],['31,54 €','31.54'],['USD 31.54','31.54'],
      ['$1,234.56','1234.56'],['1.234,56 €','1234.56'],['1\u202f234,56 ₽','1234.56'],['123456789012.123456','123456789012.123456']]) {
      const result=await capture(anon,phone2.token,uuid(),input,'USD');
      assert.equal(result.state,'recorded',input);
      const stored=(await admin.query("select t->>'amount' amount from public.mora_households h,jsonb_array_elements(h.snapshot->'transactions') t where h.id=$1 and t->>'externalID'=$2",[h,'wallet:'+result.id])).rows[0].amount;
      assert.equal(stored,'-'+expected,input);
    }
  });
  await check('recognized amount currency is inferred while symbol-free amounts stay pending',async()=>{
    const inferred=await capture(anon,phone2.token,uuid(),'$31.54','');
    assert.equal(inferred.state,'recorded');
    assert.equal(inferred.currency,'USD'); assert.equal(inferred.currency_inferred,true);
    const unknown=await capture(anon,phone2.token,uuid(),'31.54','');
    assert.equal(unknown.state,'pending'); assert.equal(unknown.reason,'Не получена валюта покупки');
    const explicitForeign=await capture(anon,phone2.token,uuid(),'$31.54','EUR');
    assert.equal(explicitForeign.state,'pending');
    assert.equal(explicitForeign.reason,'Валюта покупки отличается от валюты счета');
    await rpc(owner,'mora_resolve_capture',[h,unknown.id,accountID,'','',true]);
    await rpc(owner,'mora_resolve_capture',[h,explicitForeign.id,accountID,'','',true]);
  });
  await check('malformed, nonpositive, excessive and duplicate-symbol amounts stay pending',async()=>{
    const before=(await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length;
    for (const input of ['', '$0.00', '-31.54', '$31.54 USD', '$31.54junk', '31$54', '12,34.56', '1000000000000', '0.0000001']) {
      const result=await capture(anon,phone2.token,uuid(),input,'USD');
      assert.equal(result.state,'pending',input);
      assert.equal(result.reason,'Не получена положительная сумма',input);
      await rpc(owner,'mora_resolve_capture',[h,result.id,accountID,'','',true]);
    }
    assert.equal((await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length,before);
  });
  await check('the parser stays private and capture RPC remains available to phone tokens',async()=>{
    await denied(()=>rpc(anon,'mora_parse_payment_amount',['$31.54']));
    await denied(()=>rpc(owner,'mora_parse_payment_amount',['$31.54']));
    await denied(()=>rpc(anon,'mora_parse_payment_currency',['$31.54']));
    await denied(()=>rpc(owner,'mora_parse_payment_currency',['$31.54']));
    await denied(()=>capture(anon,'0'.repeat(64),uuid(),'$31.54'));
  });
  const eurAccount=uuid().toUpperCase();
  const accountJSON={id:eurAccount,name:'EUR review account',currency:'EUR',kind:'checking',openingBalance:0,color:'green',archived:false,conversionFeePercent:0.23};
  const latestForReview=await rpc(owner,'mora_get_household',[h]);
  const withAccount=(await admin.query("select jsonb_set(snapshot,'{accounts}',(snapshot->'accounts') || $2::jsonb)::text value from public.mora_households where id=$1",[h,JSON.stringify([accountJSON])])).rows[0].value;
  assert.equal(await rpc(owner,'mora_save_household',[h,latestForReview.version,withAccount]),true);
  const eurPhone=await rpc(owner,'mora_create_phone_token',[h,eurAccount,'Wallet EUR']);
  await check('formatted dollar amount is accepted for automatic USD to EUR conversion',async()=>{
    const merchant='Uniqlo USA LLC UNIQLO_US-';
    const received=await capture(anon,eurPhone.token,uuid(),'$14.90','',merchant);
    assert.equal(received.state,'pending');
    assert.equal(received.currency,'USD'); assert.equal(received.currency_inferred,true);
    assert.equal(received.reason,null); assert.equal(received.next_step,'mora_conversion');
    const pending=(await rpc(owner,'mora_list_pending',[h])).find(item=>item.id===received.id);
    assert.equal(pending.currency,'USD');
    assert.equal(pending.reason,'Валюта покупки отличается от валюты счета');
    const transaction={id:uuid(),date,merchant,amount:-13.44,accountID:eurAccount,kind:'expense',categoryID,
      note:'Apple Wallet',tags:['Apple Wallet'],conversion:{originalAmount:-14.90,originalCurrency:'USD',accountCurrency:'EUR',
        rate:0.9,date:'2026-10-16T00:00:00Z',provider:'Visa',bankFeePercent:0.23}};
    const booked=await rpc(member,'mora_review_capture',[h,received.id,transaction]);
    assert(booked.snapshot.transactions.some(item=>item.id===received.id.toUpperCase() && item.externalID==='wallet:'+received.id));
    const stored=(await admin.query('select currency,state from public.mora_captures where id=$1',[received.id])).rows[0];
    assert.equal(stored.currency,'USD'); assert.equal(stored.state,'recorded');
  });
  const reviewedCapture=await capture(anon,eurPhone.token,uuid(),'$31.54','');
  const reviewedTransaction={id:uuid(),date:'2026-10-16T20:19:00Z',merchant:'Cafe · Apple Wallet · Test phone · 20:19',amount:-28.45,
    accountID:eurAccount,kind:'expense',categoryID,note:'Edited review note',tags:['Apple Wallet','reviewed'],externalID:'must-be-replaced',
    conversion:{originalAmount:-31.54,originalCurrency:'USD',accountCurrency:'EUR',rate:0.9,date:'2026-10-16T00:00:00Z',provider:'Visa',bankFeePercent:0.23}};
  await check('review saves currency conversion and every edited transaction field atomically',async()=>{
    const result=await rpc(member,'mora_review_capture',[h,reviewedCapture.id,reviewedTransaction]);
    const tx=result.snapshot.transactions.find(t=>t.externalID==='wallet:'+reviewedCapture.id);
    assert.deepEqual(tx,{...reviewedTransaction,id:reviewedCapture.id.toUpperCase(),externalID:'wallet:'+reviewedCapture.id});
    assert.equal((await rpc(owner,'mora_list_pending',[h])).some(c=>c.id===reviewedCapture.id),false);
    const state=(await admin.query('select state,transaction_id from public.mora_captures where id=$1',[reviewedCapture.id])).rows[0];
    assert.equal(state.state,'recorded'); assert.equal(state.transaction_id,reviewedCapture.id);
  });
  await check('a retry preserves the first review and never duplicates or overwrites it',async()=>{
    const before=await rpc(owner,'mora_get_household',[h]);
    const retry=await rpc(owner,'mora_review_capture',[h,reviewedCapture.id,{...reviewedTransaction,merchant:'Retry must not overwrite'}]);
    assert.equal(retry.version,before.version);
    assert.deepEqual(retry.snapshot,before.snapshot);
  });
  await check('review rejects non-members, phone tokens, invalid accounts and inconsistent conversions',async()=>{
    const pending=await capture(anon,eurPhone.token,uuid(),'$31.54','');
    await denied(()=>rpc(outsider,'mora_review_capture',[h,pending.id,reviewedTransaction]));
    await denied(()=>rpc(anon,'mora_review_capture',[h,pending.id,reviewedTransaction]));
    const before=await rpc(owner,'mora_get_household',[h]);
    for(const invalid of [{...reviewedTransaction,accountID:uuid()},{...reviewedTransaction,amount:0},
      {...reviewedTransaction,conversion:{...reviewedTransaction.conversion,rate:1}},
      {...reviewedTransaction,importBatchID:uuid()}]) {
      await assert.rejects(()=>rpc(owner,'mora_review_capture',[h,pending.id,invalid]));
    }
    assert.equal((await rpc(owner,'mora_get_household',[h])).version,before.version);
    assert.equal((await rpc(owner,'mora_list_pending',[h])).some(c=>c.id===pending.id),true);
    await rpc(owner,'mora_resolve_capture',[h,pending.id,accountID,'','',true]);
    await assert.rejects(()=>rpc(owner,'mora_review_capture',[h,pending.id,reviewedTransaction]));
  });
  await check('two reviewers produce one transaction and full-form transfers also work',async()=>{
    const pending=await capture(anon,phone2.token,uuid(),'','');
    const transfer={id:uuid(),date,merchant:'Wallet transfer review',amount:-10,accountID,kind:'transfer',
      note:'Transfer from full form',tags:['Apple Wallet'],destinationAccountID:eurAccount,destinationAmount:9};
    const before=await rpc(owner,'mora_get_household',[h]);
    const results=await Promise.all([rpc(owner,'mora_review_capture',[h,pending.id,transfer]),rpc(member,'mora_review_capture',[h,pending.id,transfer])]);
    assert(results.every(r=>r.version===before.version+1));
    assert.equal(results[0].snapshot.transactions.filter(t=>t.externalID==='wallet:'+pending.id).length,1);
    assert.equal(results[0].snapshot.transactions.find(t=>t.externalID==='wallet:'+pending.id).destinationAmount,9);
  });
  await check('Wallet import collection is member-only, groups all phones and dates, and serializes concurrent Macs',async()=>{
    await denied(()=>rpc(outsider,'mora_collect_wallet_import',[h]));
    await denied(()=>rpc(anon,'mora_collect_wallet_import',[h]));
    const before=await rpc(owner,'mora_get_household',[h]);
    const expected=before.snapshot.transactions.filter(t=>t.externalID?.startsWith('wallet:'));
    assert(expected.length>2);
    const results=await Promise.all([rpc(owner,'mora_collect_wallet_import',[h]),rpc(member,'mora_collect_wallet_import',[h])]);
    assert.equal(results.filter(r=>r.batch_id).length,1);
    const after=await rpc(owner,'mora_get_household',[h]);
    assert.equal(after.version,before.version+1);
    assert.equal(after.snapshot.imports.length,1);
    const batch=after.snapshot.imports[0];
    assert.equal(batch.source,'Apple Shortcuts');
    assert.equal(batch.totalRows,expected.length);
    assert.equal(batch.transactions.length,expected.length);
    assert.equal(new Set(batch.transactions.map(t=>t.id)).size,expected.length);
    assert(after.snapshot.transactions.every(t=>t.importBatchID===batch.id));
    assert.equal(batch.accountNames[accountID],'Shared test account');
    const retry=await rpc(owner,'mora_collect_wallet_import',[h]);
    assert.equal(retry.batch_id,null);
    assert.deepEqual(retry.envelope,after);
  });
  await check('later Wallet arrivals form a new import and cannot reattach an already recorded purchase',async()=>{
    const before=await rpc(owner,'mora_get_household',[h]);
    const payment=await capture(anon,phone2.token,uuid(),'2','USD','New sync purchase');
    assert.equal(payment.state,'recorded');
    const result=await rpc(owner,'mora_collect_wallet_import',[h]);
    assert(result.batch_id);
    assert.equal(result.envelope.snapshot.imports.length,before.snapshot.imports.length+1);
    const batch=result.envelope.snapshot.imports.at(-1);
    assert.equal(batch.transactions.length,1);
    assert.equal(batch.transactions[0].externalID,'wallet:'+payment.id);
    // Legacy writers may omit the provenance field: the saved batch still prevents duplicates.
    const snapshot=result.envelope.snapshot;
    delete snapshot.transactions[0].importBatchID;
    assert.equal(await rpc(owner,'mora_save_household',[h,result.envelope.version,snapshot]),true);
    const retry=await rpc(owner,'mora_collect_wallet_import',[h]);
    assert.equal(retry.batch_id,null);
    assert.equal(retry.envelope.snapshot.imports.length,2);
  });
  const cardCapture=(token,amount,merchant,card,id=uuid())=>rpc(anon,'mora_capture_payment',[token,id,amount,'',merchant,date,card]);
  const cardsOf=async(client=owner)=>Object.fromEntries((await rpc(client,'mora_list_wallet_cards',[h])).map(c=>[c.card,c]));
  await check('a new Wallet card holds its purchases until a member links it in Mora',async()=>{
    const before=(await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length;
    const first=await cardCapture(phone2.token,'$4.25','Card coffee','Travel  Visa');
    assert.equal(first.state,'pending'); assert.equal(first.next_step,'mora_link_card'); assert.equal(first.card_linked,false);
    const noAmount=await cardCapture(phone2.token,'','Card transit','travel visa');
    const pending=(await rpc(owner,'mora_list_pending',[h])).filter(c=>c.card==='Travel Visa');
    assert.equal(pending.length,2); assert(pending.every(c=>c.card_linked===false && c.reason==='Новая карта: выберите для неё счёт'));
    const card=(await cardsOf(member))['Travel Visa'];
    assert.equal(card.account_id,null); assert.equal(card.default_account_id,accountID.toLowerCase()); assert.equal(card.pending_count,2);
    assert.equal((await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length,before);
    await denied(()=>rpc(anon,'mora_list_wallet_cards',[h]));
    await denied(()=>rpc(outsider,'mora_list_wallet_cards',[h]));
    await denied(()=>rpc(anon,'mora_link_wallet_card',[h,card.id,eurAccount]));
    await denied(()=>rpc(outsider,'mora_link_wallet_card',[h,card.id,eurAccount]));
    await assert.rejects(()=>rpc(owner,'mora_link_wallet_card',[h,card.id,uuid()]));
    assert.equal(await rpc(owner,'mora_link_wallet_card',[h,card.id,eurAccount]),2);
    const moved=(await rpc(owner,'mora_list_pending',[h])).filter(c=>c.card==='Travel Visa');
    assert(moved.every(c=>c.account_id===eurAccount.toLowerCase() && c.card_linked===true));
    assert.equal(moved.find(c=>c.id===first.id).reason,'Валюта покупки отличается от валюты счета');
    assert.equal(moved.find(c=>c.id===noAmount.id).reason,'Не получена положительная сумма');
    const next=await cardCapture(phone2.token,'€3,10','Card bakery','TRAVEL VISA');
    assert.equal(next.state,'recorded'); assert.equal(next.card_linked,true);
    const tx=(await rpc(owner,'mora_get_household',[h])).snapshot.transactions.find(t=>t.externalID==='wallet:'+next.id);
    assert.equal(tx.accountID,eurAccount);
    for (const id of [first.id,noAmount.id]) await rpc(owner,'mora_resolve_capture',[h,id,accountID,'','',true]);
  });
  await check('first card review validates, links and books atomically without changing a committed retry',async()=>{
    const payment=await cardCapture(phone2.token,'','Review shop','Review Visa');
    const waiting=await cardCapture(phone2.token,'$8.00','Second purchase','Review Visa');
    const card=(await cardsOf())['Review Visa'];
    const reviewed={id:uuid(),date,merchant:'Confirmed amount',amount:-7.4,accountID,kind:'expense',note:'Reviewed',tags:['Apple Wallet']};
    await assert.rejects(()=>rpc(owner,'mora_review_capture',[h,payment.id,{...reviewed,amount:0}]));
    assert.equal((await cardsOf())['Review Visa'].account_id,null);
    const result=await rpc(owner,'mora_review_capture',[h,payment.id,reviewed]);
    const recorded=result.snapshot.transactions.find(t=>t.externalID==='wallet:'+payment.id);
    assert.equal(recorded.amount,-7.4); assert.equal(recorded.merchant,'Confirmed amount');
    assert.equal((await cardsOf())['Review Visa'].account_id,accountID.toLowerCase());
    const pending=(await rpc(owner,'mora_list_pending',[h])).find(c=>c.id===waiting.id);
    assert.equal(pending.card_linked,true); assert.equal(pending.reason,null);
    const retry=await rpc(owner,'mora_review_capture',[h,payment.id,{...reviewed,accountID:eurAccount,amount:-100}]);
    assert.deepEqual(retry,result);
    assert.equal((await cardsOf())['Review Visa'].account_id,accountID.toLowerCase());
  });
  await check('purchases without a card keep the phone key account and old senders keep working',async()=>{
    const withoutCard=await cardCapture(phone2.token,'$1.00','No card text','');
    const legacy=await capture(anon,phone2.token,uuid(),'1.00','USD','Legacy sender');
    assert.equal(withoutCard.state,'recorded'); assert.equal(withoutCard.card,null); assert.equal(legacy.state,'recorded');
  });
  await check('configured Wallet setup routes each card before the first purchase and holds unknown cards',async()=>{
    const cards=[{card:'Chase Visa 1234',account_id:accountID},{card:'Raiffeisen Visa',account_id:eurAccount}];
    await denied(()=>rpc(anon,'mora_create_wallet_setup',[h,'Configured iPhone',JSON.stringify(cards)]));
    await denied(()=>rpc(outsider,'mora_create_wallet_setup',[h,'Configured iPhone',JSON.stringify(cards)]));
    const before=(await admin.query('select count(*)::int n from public.mora_phone_tokens')).rows[0].n;
    for (const invalid of [[],[{card:'',account_id:accountID}],
      [{card:'Chase',account_id:uuid()}],
      [{card:' Chase ',account_id:accountID},{card:'CHASE',account_id:eurAccount}]]) {
      await assert.rejects(()=>rpc(owner,'mora_create_wallet_setup',[h,'Configured iPhone',JSON.stringify(invalid)]));
    }
    assert.equal((await admin.query('select count(*)::int n from public.mora_phone_tokens')).rows[0].n,before);
    const setup=await rpc(owner,'mora_create_wallet_setup',[h,'Configured iPhone',JSON.stringify(cards)]);
    assert.equal((await rpc(owner,'mora_list_wallet_cards',[h])).filter(c=>c.token_id===setup.id).length,2);
    const chase=await cardCapture(setup.token,'$3.00','MTA','chase visa 1234');
    const raif=await cardCapture(setup.token,'€4.00','Cafe','Raiffeisen Visa');
    assert.equal(chase.state,'recorded'); assert.equal(raif.state,'recorded');
    const ledger=(await rpc(owner,'mora_get_household',[h])).snapshot;
    assert.equal(ledger.transactions.find(t=>t.externalID==='wallet:'+chase.id).accountID,accountID);
    assert.equal(ledger.transactions.find(t=>t.externalID==='wallet:'+raif.id).accountID,eurAccount);
    assert(ledger.transactions.find(t=>t.externalID==='wallet:'+chase.id).note.toLowerCase().includes('chase visa 1234'));
    const unknown=await cardCapture(setup.token,'$3.00','MTA','Another Visa');
    const missingID=uuid();
    const missing=await cardCapture(setup.token,'$3.00','MTA','',missingID);
    assert.equal(unknown.state,'pending'); assert.equal(missing.state,'pending');
    assert(missing.reason.includes('карта оплаты'));
    const pending=await rpc(owner,'mora_list_pending',[h]);
    assert.equal(pending.find(c=>c.id===missing.id).card_required,true);
    assert.equal(pending.find(c=>c.id===missing.id).card_id,null);
    assert.equal(pending.find(c=>c.id===missing.id).account_id,'00000000-0000-0000-0000-000000000000');
    assert.equal((await cardCapture(setup.token,'$3.00','MTA','',missingID)).duplicate,true);
    assert.equal((await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length,ledger.transactions.length);
    await rpc(owner,'mora_revoke_phone_token',[setup.id]);
    await denied(()=>cardCapture(setup.token,'$3.00','MTA','Chase Visa 1234'));
  });
  await check('a multi-currency card books each currency to its account and the rest to the main account',async()=>{
    const rsdAccount=uuid().toUpperCase(), usdExtra=uuid().toUpperCase();
    const latest=await rpc(owner,'mora_get_household',[h]);
    const added=[{id:rsdAccount,name:'Raif RSD',currency:'RSD',kind:'checking',openingBalance:0,color:'green',archived:false},
                 {id:usdExtra,name:'Raif USD',currency:'USD',kind:'checking',openingBalance:0,color:'green',archived:false}];
    const withAccounts=(await admin.query("select jsonb_set(snapshot,'{accounts}',(snapshot->'accounts') || $2::jsonb)::text value from public.mora_households where id=$1",[h,JSON.stringify(added)])).rows[0].value;
    assert.equal(await rpc(owner,'mora_save_household',[h,latest.version,withAccounts]),true);
    for (const [input,currency,amount] of [['RSD 1,234.00','RSD','1234.00'],['1.234,50 RSD','RSD','1234.50'],['HUF 990','HUF','990'],['$3.00','USD','3.00'],['3.00','','3.00']]) {
      assert.equal((await admin.query('select public.mora_parse_payment_currency($1) c',[input])).rows[0].c,currency||null);
      assert.equal((await admin.query('select public.mora_parse_payment_amount($1)::text a',[input])).rows[0].a,amount);
    }
    const setup=await rpc(owner,'mora_create_wallet_setup',[h,'Multi-currency iPhone',JSON.stringify([{card:'Visa Debit for Priv Individuals',account_id:eurAccount}])]);
    const card=(await rpc(owner,'mora_list_wallet_cards',[h])).find(c=>c.token_id===setup.id);
    assert.deepEqual(card.account_ids,[]);
    const early=await cardCapture(setup.token,'','Waiting dinars','Visa Debit for Priv Individuals');
    await denied(()=>rpc(anon,'mora_set_wallet_card_accounts',[h,card.id,[rsdAccount]]));
    await denied(()=>rpc(outsider,'mora_set_wallet_card_accounts',[h,card.id,[rsdAccount]]));
    await assert.rejects(()=>rpc(owner,'mora_set_wallet_card_accounts',[h,card.id,[uuid()]]));
    await assert.rejects(()=>rpc(owner,'mora_set_wallet_card_accounts',[h,card.id,[usdExtra,accountID]]),/one account per currency/);
    assert.equal(await rpc(owner,'mora_set_wallet_card_accounts',[h,card.id,[rsdAccount,eurAccount,usdExtra]]),1,'the main account is ignored among other currencies');
    assert.equal(await rpc(owner,'mora_set_wallet_card_accounts',[h,card.id,[rsdAccount,usdExtra]]),1);
    assert.deepEqual((await rpc(owner,'mora_list_wallet_cards',[h])).find(c=>c.id===card.id).account_ids.sort(),[rsdAccount,usdExtra].map(x=>x.toLowerCase()).sort());
    const dinars=await cardCapture(setup.token,'RSD 1,234.00','Maxi','Visa Debit for Priv Individuals');
    const dollars=await cardCapture(setup.token,'$3.00','Amazon','visa debit for priv individuals');
    const euros=await cardCapture(setup.token,'€4.00','Cafe','Visa Debit for Priv Individuals');
    const forints=await cardCapture(setup.token,'HUF 990','Budapest','Visa Debit for Priv Individuals');
    assert.equal(dinars.state,'recorded'); assert.equal(dollars.state,'recorded'); assert.equal(euros.state,'recorded');
    assert.equal(forints.state,'pending'); assert.equal(forints.reason,null,'another currency goes to the main account for conversion');
    const ledger=(await rpc(owner,'mora_get_household',[h])).snapshot;
    const accountOf=id=>ledger.transactions.find(t=>t.externalID==='wallet:'+id).accountID;
    assert.equal(accountOf(dinars.id),rsdAccount); assert.equal(accountOf(dollars.id),usdExtra); assert.equal(accountOf(euros.id),eurAccount);
    const pending=await rpc(owner,'mora_list_pending',[h]);
    assert.equal(pending.find(c=>c.id===forints.id).account_id,eurAccount.toLowerCase());
    assert.equal(pending.find(c=>c.id===early.id).account_id,eurAccount.toLowerCase());
    assert.equal(await rpc(owner,'mora_link_wallet_card',[h,card.id,rsdAccount]),2);
    assert.deepEqual((await rpc(owner,'mora_list_wallet_cards',[h])).find(c=>c.id===card.id).account_ids,[usdExtra.toLowerCase()]);
    assert.equal(await rpc(owner,'mora_set_wallet_card_accounts',[h,card.id,[]]),2);
    for (const id of [forints.id,early.id]) await rpc(owner,'mora_resolve_capture',[h,id,eurAccount,'','',true]);
  });
  await check('AI agent keys read context and record one rollbackable import',async()=>{
    const agent=await rpc(owner,'mora_create_agent_token',[h,'Claude']);
    await denied(()=>rpc(outsider,'mora_create_agent_token',[h,'Other']));
    await denied(()=>anon.query('select * from public.mora_agent_tokens'));
    const context=await rpc(anon,'mora_agent_context',[agent.token]);
    assert(context.accounts.some(a=>a.name==='Shared test account'));
    assert(!JSON.stringify(context).includes(agent.token));
    const rows=[{date:'2026-10-20',description:'Cafe latte',amount:4.5,account:'shared test account'},
      {date:'2026-10-20',description:'Cafe latte',amount:4.5,account:'Shared test account'},
      {date:new Date().toISOString().slice(0,10),description:'Book',amount:12,account:'Shared test account',external_id:'statement-1'}];
    const result=await rpc(anon,'mora_agent_add_transactions',[agent.token,JSON.stringify(rows),'Statement',true]);
    assert.equal(result.added,3,'Identical rows in one request are separate purchases');
    assert.equal(result.transactions[0].category,'Cafe');
    const ledger=(await rpc(owner,'mora_get_household',[h])).snapshot;
    const batch=ledger.imports.find(b=>b.id===result.import_id.toUpperCase());
    assert.equal(batch.source,'AI agent'); assert.equal(batch.transactions.length,3);
    assert(ledger.transactions.filter(t=>t.importBatchID===batch.id).every(t=>t.date.endsWith('T12:00:00Z')));
    const again=await rpc(anon,'mora_agent_add_transactions',[agent.token,JSON.stringify([rows[0],{...rows[2],date:'2026-10-25'}]),null,true]);
    assert.equal(again.added,0); assert.equal(again.skipped_duplicates.length,2);
    const version=(await rpc(owner,'mora_get_status',[h])).version;
    await assert.rejects(()=>rpc(anon,'mora_agent_add_transactions',[agent.token,
      JSON.stringify([{date:'2026-10-26',description:'Valid',amount:1,account:'Shared test account'},{date:'2026-10-26',description:'Bad',amount:1.234,account:'Missing'}]),null,true]),
      error=>error.message.includes('row 2'));
    assert.equal((await rpc(owner,'mora_get_status',[h])).version,version,'A rejected request records nothing');
    // The MCP function, with PostgREST replaced by the anonymous database role.
    const {handle}=await import('../supabase/functions/mora-mcp/index.ts');
    const env={url:'https://example-project.supabase.co',key:'sb_publishable_test',fetch:async(url,init)=>{
      const name=new URL(url).pathname.split('/').pop(), body=JSON.parse(init.body), names=Object.keys(body);
      assert.equal(init.headers.apikey,'sb_publishable_test'); assert.equal(init.headers.authorization,undefined);
      try {
        const values=names.map(n=>body[n]!==null&&typeof body[n]==='object'?JSON.stringify(body[n]):body[n]);
        const value=(await anon.query(`select public.${name}(${names.map((n,i)=>`${n}=>$${i+1}`).join(',')}) as value`,values)).rows[0].value;
        return new Response(JSON.stringify(value));
      } catch (error) { return new Response(JSON.stringify({message:error.message,code:error.code}),{status:400}); }
    }};
    const mcp=async(message,token=agent.token)=>{
      const response=await handle(new Request(`${env.url}/functions/v1/mora-mcp/${token}`,{method:'POST',body:JSON.stringify(message)}),env);
      return response.status===200?response.json():response.status;
    };
    assert.equal((await mcp({jsonrpc:'2.0',id:1,method:'initialize',params:{protocolVersion:'2025-06-18'}})).result.protocolVersion,'2025-06-18');
    assert.equal(await mcp({jsonrpc:'2.0',method:'notifications/initialized'}),202);
    assert.deepEqual((await mcp({jsonrpc:'2.0',id:2,method:'tools/list'})).result.tools.map(t=>t.name),['get_mora_context','add_transactions']);
    assert.equal(await mcp({jsonrpc:'2.0',id:3,method:'tools/list'},'not-a-key'),404);
    const read=(await mcp({jsonrpc:'2.0',id:4,method:'tools/call',params:{name:'get_mora_context',arguments:{}}})).result;
    assert(read.structuredContent.recent_transactions.some(t=>t.description==='Book'));
    const write=(await mcp({jsonrpc:'2.0',id:5,method:'tools/call',params:{name:'add_transactions',
      arguments:{source:'MCP check',transactions:[{date:'2026-10-27',description:'Salary',amount:500,kind:'income',account:'Shared test account'}]}}})).result;
    assert.equal(write.isError,undefined); assert.equal(write.structuredContent.added,1);
    const invalid=(await mcp({jsonrpc:'2.0',id:6,method:'tools/call',params:{name:'add_transactions',
      arguments:{transactions:[{date:'2026-10-27',description:'X',amount:1,account:'Missing'}]}}})).result;
    assert.equal(invalid.isError,true); assert(invalid.content[0].text.includes('row 1'));
    assert.equal(await rpc(member,'mora_revoke_agent_token',[agent.id]),true);
    await denied(()=>rpc(anon,'mora_agent_context',[agent.token]));
    assert.deepEqual(await rpc(owner,'mora_list_agent_tokens',[h]),[]);
    const revoked=(await mcp({jsonrpc:'2.0',id:7,method:'tools/call',params:{name:'get_mora_context',arguments:{}}})).result;
    assert.equal(revoked.isError,true); assert(revoked.content[0].text.includes('revoked'));
  });
  await check('the Telegram form books purchases with its account and category through a phone key',async()=>{
    const phone=await rpc(owner,'mora_create_phone_token',[h,accountID,'Telegram · Настя']);
    const now=new Date().toISOString();
    const add=(id,amount,currency,merchant,category=null,account=accountID)=>
      rpc(anon,'mora_phone_add_purchase',[phone.token,id,account,amount,currency,merchant,category,'наличные',now]);
    const ctx=await rpc(anon,'mora_phone_context',[phone.token]);
    assert(ctx.accounts.some(a=>a.id===accountID.toLowerCase()&&a.currency==='USD'));
    assert(ctx.categories.some(c=>c.name==='Cafe'));
    assert.equal(ctx.default_account_id,accountID.toLowerCase());
    assert(!JSON.stringify(ctx).includes(phone.token));
    const event=uuid();
    const booked=await add(event,'7.25','usd','  Corner   shop ',categoryID);
    assert.equal(booked.state,'recorded'); assert.equal(booked.category,'Cafe'); assert.equal(booked.account,'Shared test account');
    assert.equal((await add(event,'7.25','USD','Corner shop',categoryID)).duplicate,true);
    const tx=(await rpc(owner,'mora_get_household',[h])).snapshot.transactions.find(t=>t.externalID==='wallet:'+booked.id);
    assert.equal(tx.id,booked.id.toUpperCase()); assert.equal(tx.amount,-7.25); assert.equal(tx.merchant,'Corner shop');
    assert.equal(tx.categoryID,categoryID); assert.deepEqual(tx.tags,['Telegram']); assert.equal(tx.note,'наличные · Telegram · Настя');
    assert.equal((await add(uuid(),'3','USD','Cafe Central')).category,'Cafe','Mora\'s rules pick a category when the form has none');
    const foreign=await add(uuid(),'40','EUR','Markt');
    assert.equal(foreign.state,'pending'); assert.equal(foreign.reason,'Валюта покупки отличается от валюты счета');
    assert((await rpc(owner,'mora_list_pending',[h])).some(c=>c.id===foreign.id&&c.label==='Telegram · Настя'));
    await assert.rejects(()=>add(uuid(),'1.234','USD','Too precise'),/at most 2 decimals/);
    await assert.rejects(()=>add(uuid(),'1','USD','   '),/merchant/);
    await assert.rejects(()=>add(uuid(),'1','USD','X',uuid()),/expense category/);
    await assert.rejects(()=>add(uuid(),'1','USD','X',null,uuid()),/active shared account/);
    await denied(()=>rpc(anon,'mora_phone_context',['0'.repeat(64)]));
    const after=await rpc(anon,'mora_phone_context',[phone.token]);
    assert.equal(after.recent[0].merchant,'Markt');
    assert.equal(after.recent.find(r=>r.merchant==='Corner shop').category_id,categoryID.toLowerCase());
    assert.equal(after.totals.today.USD,10.25); assert.equal(after.totals.today.EUR,40);

    // The function, with PostgREST replaced by the anonymous role and Telegram by a recorder.
    const zlib=await import('node:zlib'), crypto=await import('node:crypto');
    const {WIDGET_HTML}=await import('../supabase/functions/mora-telegram/widget.ts');
    assert(zlib.deflateSync(Buffer.from(WIDGET_HTML),{level:9}).length<3800,'the widget fits Telegram\'s 4 KB compressed limit');
    const {handle}=await import('../supabase/functions/mora-telegram/index.ts');
    const sent=[], botToken='123:test-token', nastya=4242, stranger=777;
    const env={url:'https://example-project.supabase.co',key:'sb_publishable_test',botToken,phoneToken:phone.token,
      webhookSecret:'hook-secret',allowedUsers:new Set([nastya]),miniAppUrl:'https://example.github.io/miniapp/',miniAppLink:'https://t.me/mora_test_bot/add',
      fetch:async(url,init)=>{
        const u=new URL(url), body=JSON.parse(init.body);
        if (u.hostname==='api.telegram.org') {
          const method=u.pathname.split('/').pop(); sent.push({method,beta:u.pathname.startsWith('/beta/'),body});
          return new Response(JSON.stringify({ok:true,result:method==='sendWidget'?{message_id:9}:true}));
        }
        const name=u.pathname.split('/').pop(), names=Object.keys(body);
        try {
          const value=(await anon.query(`select public.${name}(${names.map((n,i)=>`${n}=>$${i+1}`).join(',')}) as value`,names.map(n=>body[n]))).rows[0].value;
          return new Response(JSON.stringify(value));
        } catch (error) { return new Response(JSON.stringify({message:error.message}),{status:400}); }
      }};
    const post=(route,body,headers={})=>handle(new Request(`${env.url}/functions/v1/mora-telegram/${route}`,{method:'POST',headers,body:JSON.stringify(body)}),env);
    const initData=(user,authDate=Math.floor(Date.now()/1000))=>{
      const p=new URLSearchParams({auth_date:String(authDate),query_id:'AAH',user:JSON.stringify({id:user,first_name:'Настя'})});
      const check=[...p.entries()].map(([k,v])=>`${k}=${v}`).sort().join('\n');
      const secret=crypto.createHmac('sha256','WebAppData').update(botToken).digest();
      p.set('hash',crypto.createHmac('sha256',secret).update(check).digest('hex'));
      return p.toString();
    };
    const form=await (await post('api/context',{init_data:initData(nastya)})).json();
    assert(form.accounts.some(a=>a.name==='Shared test account'));
    assert.equal((await post('api/context',{init_data:initData(stranger)})).status,400);
    assert.equal((await post('api/context',{init_data:initData(nastya).replace(/hash=([0-9a-f])/,(_, digit)=>'hash='+(digit==='0'?'1':'0'))})).status,400);
    assert.equal((await post('api/context',{init_data:initData(nastya,Math.floor(Date.now()/1000)-2*86400)})).status,400,'old initData expires');
    const purchase={init_data:initData(nastya),event_id:uuid(),account_id:accountID.toLowerCase(),amount:5.5,currency:'USD',merchant:'Bakery',category_id:categoryID.toLowerCase(),note:''};
    const result=await (await post('api/purchase',purchase)).json();
    assert.equal(result.state,'recorded'); assert(result.message.startsWith('✓ Bakery'));
    assert.deepEqual(sent.splice(0).map(s=>[s.method,s.body.chat_id]),[['sendMessage',nastya]],'a receipt goes to the chat');
    assert.equal((await (await post('api/purchase',purchase)).json()).duplicate,true);
    assert.equal(sent.splice(0).length,0,'a retried purchase sends no second receipt');
    const bad=await post('api/purchase',{...purchase,event_id:uuid(),amount:-1});
    assert.equal(bad.status,400); assert.match((await bad.json()).error,/больше нуля/);

    assert.equal((await post('webhook',{message:{chat:{id:stranger,type:'private'},from:{id:stranger},text:'/start'}},{'x-telegram-bot-api-secret-token':'wrong'})).status,403);
    const hook=(update)=>post('webhook',update,{'x-telegram-bot-api-secret-token':'hook-secret'});
    await hook({message:{chat:{id:stranger,type:'private'},from:{id:stranger},text:'/start'}});
    assert.match(sent.splice(0)[0].body.text,new RegExp(`Telegram ID: ${stranger}`));
    await hook({message:{chat:{id:nastya,type:'private'},from:{id:nastya},text:'/widget'}});
    const widget=sent.splice(0)[0];
    assert.equal(widget.method,'sendWidget'); assert.equal(widget.beta,false,'Bot API 10.4 is released'); assert.equal(widget.body.allow_queries,true);
    assert.equal(widget.body.html,WIDGET_HTML);
    const state=JSON.parse(widget.body.chat_data);
    assert(Buffer.byteLength(widget.body.chat_data)<=1024); assert.equal(state.l,env.miniAppLink); assert.equal(state.r[0][0],'Bakery');
    await hook({widget_query:{id:'wq1',from:{id:nastya},chat:{id:nastya,type:'private'},message_id:9,data:`q|2.40|0|${state.r[0][2]}`}});
    const [edit,answer]=sent.splice(0);
    assert.equal(edit.method,'editMessageWidgetData'); assert.equal(edit.body.message_id,9);
    assert.equal(answer.method,'answerWidgetQuery'); assert.equal(answer.body.widget_query_id,'wq1'); assert.match(answer.body.data,/^✓ Bakery −2,40 USD/);
    await hook({widget_query:{id:'wq1',from:{id:nastya},chat:{id:nastya,type:'private'},message_id:9,data:`q|2.40|0|${state.r[0][2]}`}});
    assert.match(sent.splice(0)[1].body.data,/Уже записано/,'a repeated widget query records nothing new');
    await hook({widget_query:{id:'wq3',from:{id:nastya},chat:{id:nastya,type:'private'},message_id:9,data:'n'}});
    const [formMessage,formAnswer]=sent.splice(0);
    assert.equal(formMessage.method,'sendMessage'); assert.equal(formMessage.body.chat_id,nastya);
    assert.equal(formMessage.body.reply_markup.inline_keyboard[0][0].web_app.url,env.miniAppUrl,'without a t.me link the widget gets a form button');
    assert.match(formAnswer.body.data,/Кнопка формы/);
    await hook({widget_query:{id:'wq2',from:{id:stranger},chat:{id:stranger,type:'private'},message_id:3,data:'r'}});
    assert.match(sent.splice(0)[0].body.data,/^✗/);
    assert.equal((await rpc(owner,'mora_get_household',[h])).snapshot.transactions.filter(t=>t.merchant==='Bakery').length,2);
    await rpc(owner,'mora_revoke_phone_token',[phone.id]);
    assert.match((await (await post('api/context',{init_data:initData(nastya)})).json()).error,/Ключ телефона отозван/);
    // Settings from Vault, read only by the service role.
    await admin.query(`insert into vault.decrypted_secrets values ('mora_telegram_bot_token','vault-bot'),('mora_telegram_allowed_users','1, 2'),('other_secret','x')`);
    await denied(()=>rpc(anon,'mora_telegram_settings'));
    const service=await connect(null,'service_role');
    const settings=await rpc(service,'mora_telegram_settings');
    assert.deepEqual(settings,{bot_token:'vault-bot',allowed_users:'1, 2'});
    const {loadEnvironment}=await import('../supabase/functions/mora-telegram/index.ts');
    const vars={SUPABASE_URL:'https://example-project.supabase.co',SUPABASE_SECRET_KEYS:'{"default":"sb_secret_test"}',SUPABASE_PUBLISHABLE_KEYS:'{"default":"sb_publishable_test"}',TELEGRAM_MINIAPP_URL:'https://from-secret/'};
    const loaded=await loadEnvironment(n=>vars[n]??'',async(url,init)=>{
      assert(url.endsWith('/rest/v1/rpc/mora_telegram_settings')); assert.equal(init.headers.apikey,'sb_secret_test');
      return new Response(JSON.stringify(settings));
    });
    assert.equal(loaded.botToken,'vault-bot'); assert.deepEqual([...loaded.allowedUsers],[1,2]);
    assert.equal(loaded.miniAppUrl,'https://from-secret/','function secrets take precedence'); assert.equal(loaded.key,'sb_publishable_test');
  });
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261109033857_same_currency_purchase_fee.sql'),'utf8'));
  await check('same-currency fees apply once to automatic and reviewed purchases and agent imports',async()=>{
    const before=await rpc(owner,'mora_get_household',[h]);
    const next=structuredClone(before.snapshot);
    next.schemaVersion=5;
    next.accounts.find(a=>a.id===accountID).sameCurrencyFeePercent=2;
    assert.equal(await rpc(owner,'mora_save_household',[h,before.version,next]),true);
    const phone=await rpc(owner,'mora_create_phone_token',[h,accountID,'Fee test']);
    const eventID=uuid();
    const automatic=await capture(anon,phone.token,eventID,'4.20','USD','Fee automatic');
    assert.equal(automatic.state,'recorded');
    assert.equal((await capture(anon,phone.token,eventID,'4.20','USD','Fee automatic')).duplicate,true);
    let ledger=(await rpc(owner,'mora_get_household',[h])).snapshot;
    let item=ledger.transactions.find(t=>t.externalID==='wallet:'+automatic.id);
    assert.equal(item.amount,-4.28); assert.equal(item.sameCurrencyFee.originalAmount,-4.2);
    const pending=await capture(anon,phone.token,uuid(),'','USD','Fee review');
    const reviewed={id:uuid(),date,merchant:'Fee review',amount:-3.06,accountID,kind:'expense',note:'',tags:[],sameCurrencyFee:{originalAmount:-3,percent:2}};
    await assert.rejects(()=>rpc(owner,'mora_review_capture',[h,pending.id,{...reviewed,amount:-3.07}]));
    const recorded=await rpc(owner,'mora_review_capture',[h,pending.id,reviewed]);
    item=recorded.snapshot.transactions.find(t=>t.externalID==='wallet:'+pending.id);
    assert.equal(item.amount,-3.06); assert.equal(item.sameCurrencyFee.originalAmount,-3);
    const agent=await rpc(owner,'mora_create_agent_token',[h,'Fee test']);
    await rpc(anon,'mora_agent_add_transactions',[agent.token,JSON.stringify([{date:'2026-10-20',description:'Fee agent',amount:10,account:'Shared test account'}]),null,true]);
    ledger=(await rpc(owner,'mora_get_household',[h])).snapshot;
    item=ledger.transactions.find(t=>t.merchant==='Fee agent');
    assert.equal(item.amount,-10.2); assert.equal(item.sameCurrencyFee.originalAmount,-10);
    const legacy={...ledger,schemaVersion:4};
    const latest=await rpc(owner,'mora_get_household',[h]);
    await assert.rejects(()=>rpc(owner,'mora_save_household',[h,latest.version,legacy]));
    const telegram=await rpc(owner,'mora_create_phone_token',[h,accountID,'Telegram fee test']);
    const viaForm=await rpc(anon,'mora_phone_add_purchase',[telegram.token,uuid(),accountID,'10','USD','Fee telegram',null,'',new Date().toISOString()]);
    assert.equal(viaForm.state,'recorded');
    item=(await rpc(owner,'mora_get_household',[h])).snapshot.transactions.find(t=>t.externalID==='wallet:'+viaForm.id);
    assert.equal(item.amount,-10.2); assert.deepEqual(item.sameCurrencyFee,{originalAmount:-10,percent:2});
  });
  await check('Wallet notifications stay in the shared inbox and retries keep one identity',async()=>{
    const phone=await rpc(owner,'mora_create_phone_token',[h,accountID,'Notification review test']);
    const eventID=uuid();
    const before=(await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length;
    const send=()=>rpc(anon,'mora_capture_wallet_review',[phone.token,eventID,'33.76','USD','',date,'']);
    const result=await send();
    assert.equal(result.state,'pending');
    const onPhone=(await rpc(owner,'mora_list_pending',[h])).find(c=>c.id===result.id);
    const onMac=(await rpc(member,'mora_list_pending',[h])).find(c=>c.id===result.id);
    assert.deepEqual(onPhone,onMac);
    assert.equal(onPhone.wallet_notification,true);
    assert.equal(onPhone.event_id,eventID);
    assert.equal(onPhone.merchant,'');
    assert.equal(onPhone.account_id,'00000000-0000-0000-0000-000000000000');
    assert.equal(onPhone.review_account_id.toUpperCase(),accountID);
    assert.equal(onPhone.reason,'Wallet не передал продавца');
    assert.equal((await send()).duplicate,true);
    assert.equal((await rpc(owner,'mora_list_pending',[h])).filter(c=>c.event_id===eventID).length,1);
    assert.equal((await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length,before);
    await denied(()=>rpc(outsider,'mora_list_pending',[h]));
    await denied(()=>rpc(anon,'mora_capture_wallet_review',['0'.repeat(64),uuid(),'1','USD','Test',date,'']));
    await rpc(member,'mora_resolve_capture',[h,result.id,accountID,'','',true]);
    assert(!(await rpc(owner,'mora_list_pending',[h])).some(c=>c.id===result.id));
    assert.equal((await send()).state,'dismissed');
  });
  await check('reviewing a complete Wallet notification on one device closes it on the other',async()=>{
    const phone=await rpc(owner,'mora_create_phone_token',[h,accountID,'Complete notification test']);
    const eventID=uuid();
    const send=()=>rpc(anon,'mora_capture_wallet_review',[phone.token,eventID,'12.50','USD','Online Store',date,'']);
    const before=(await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length;
    const result=await send();
    assert.equal(result.state,'pending','complete fields still require review');
    const pending=(await rpc(member,'mora_list_pending',[h])).find(c=>c.id===result.id);
    assert.equal(pending.merchant,'Online Store');
    assert.equal(pending.reason,'Проверьте покупку из уведомления Wallet');
    const transaction={id:uuid(),date,merchant:'Online Store',amount:-12.75,accountID,kind:'expense',note:'',tags:[],sameCurrencyFee:{originalAmount:-12.5,percent:2}};
    await denied(()=>rpc(outsider,'mora_review_capture',[h,result.id,transaction]));
    await rpc(member,'mora_review_capture',[h,result.id,transaction]);
    assert(!(await rpc(owner,'mora_list_pending',[h])).some(c=>c.id===result.id));
    assert.equal((await send()).state,'recorded');
    assert.equal((await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length,before+1);
  });
  // Reapply the latest review definition after the legacy-upgrade fee test above.
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261123203336_manual_conversion_rate.sql'),'utf8'));
  await check('notification duplicates match original converted price across card labels and both arrival orders',async()=>{
    const phone=await rpc(owner,'mora_create_phone_token',[h,eurAccount,'Duplicate test']);
    const when='2026-10-12T12:00:00Z';
    const add=(merchant,amount,at=when)=>rpc(anon,'mora_capture_payment',[phone.token,uuid(),amount,'USD',merchant,at,'Visa Debit']);
    const notify=(merchant,amount,at='2026-10-12T12:00:08Z')=>rpc(anon,'mora_capture_wallet_review',[phone.token,uuid(),amount,'USD',merchant,at,'Bank issuer']);
    const first=await add('Example Deli & Market','$12.48');
    // Both different card labels route to the same account, as in the reported purchase.
    let cards=await rpc(owner,'mora_list_wallet_cards',[h]);
    for(const c of cards.filter(c=>c.token_id===phone.id)) await rpc(owner,'mora_link_wallet_card',[h,c.id,eurAccount]);
    const tx={id:uuid(),date:when,merchant:'Example Deli & Market',amount:-11.23,accountID:eurAccount,kind:'expense',note:'',tags:[],
      conversion:{originalAmount:-12.48,originalCurrency:'USD',accountCurrency:'EUR',rate:0.9,date:when,provider:'Visa'}};
    await rpc(owner,'mora_review_capture',[h,first.id,tx]);
    const result=await notify('Example Deli & Market','12.48');
    assert.equal(result.state,'duplicate'); assert.equal(result.duplicate,true);
    assert(!(await rpc(member,'mora_list_pending',[h])).some(c=>c.id===result.id));
    const matches=await rpc(owner,'mora_list_capture_duplicates',[h]);
    assert.equal(matches.find(c=>c.id===result.id).transaction_id,first.id);
    const before=await rpc(owner,'mora_get_household',[h]);
    await rpc(member,'mora_review_capture',[h,result.id,{...tx,amount:-100}]);
    assert.deepEqual((await rpc(owner,'mora_get_household',[h])).snapshot,before.snapshot,'a stale editor cannot create a second purchase');
    const early=await notify('Reverse order','14.00');
    assert.equal(early.state,'pending');
    const late=await add('Reverse order','14.00');
    await rpc(owner,'mora_review_capture',[h,late.id,{...tx,merchant:'Reverse order',amount:-12.6,
      conversion:{...tx.conversion,originalAmount:-14}}]);
    assert((await rpc(member,'mora_list_capture_duplicates',[h])).some(c=>c.id===early.id && c.transaction_id===late.id));
    for(const [merchant,amount,at] of [['Example Deli & Market','12.49',when],['Another shop','12.48',when],
      ['Example Deli & Market','12.48','2026-10-12T12:08:00Z'],['Example Deli & Market','',when]]) {
      assert.equal((await notify(merchant,amount,at)).state,'pending');
    }
    await denied(()=>rpc(outsider,'mora_list_capture_duplicates',[h]));
    await denied(()=>rpc(anon,'mora_list_capture_duplicates',[h]));
    await denied(()=>rpc(owner,'mora_wallet_duplicate_transaction',[null,{}]));
  });
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261124050000_paired_notification_duplicates.sql'),'utf8'));
  await check('a Wallet notification and a bank-app message of one purchase are booked once in either order',async()=>{
    const phone=await rpc(owner,'mora_create_phone_token',[h,eurAccount,'Paired channel test']);
    const at='2026-10-13T21:32:00Z', bankAt='2026-10-13T21:32:07Z';
    const notify=(merchant,amount,when=at)=>rpc(anon,'mora_capture_wallet_review',[phone.token,uuid(),amount,'USD',merchant,when,'Issuer bank']);
    // The bank app names the card differently; that label is unlinked, so the message waits for review.
    const bank=(merchant,amount,when=bankAt)=>rpc(anon,'mora_capture_payment',[phone.token,uuid(),amount,'USD',merchant,when,'Bank app ··5109']);
    const booked=(id,merchant,original,when=at)=>({id:uuid(),date:when,merchant,amount:Math.round(original*90)/-100,accountID:eurAccount,kind:'expense',note:'',tags:[],
      conversion:{originalAmount:-original,originalCurrency:'USD',accountCurrency:'EUR',rate:0.9,date:when,provider:'Visa'}});
    const ledgerSize=async()=>(await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length;
    // Notification reviewed first (and renamed), bank message arrives afterwards.
    const wallet=await notify('Uber','11.75');
    assert.equal(wallet.state,'pending');
    await rpc(owner,'mora_review_capture',[h,wallet.id,booked(wallet.id,'Uber Eats',11.75)]);
    const before=await ledgerSize();
    const message=await bank('UBER *BLUESTONELANE SAN FRANCISCOUS','11.75');
    assert.equal(message.state,'duplicate'); assert.equal(message.duplicate,true); assert.equal(message.next_step,null);
    assert.equal(await ledgerSize(),before);
    assert((await rpc(member,'mora_list_capture_duplicates',[h])).some(c=>c.id===message.id && c.transaction_id===wallet.id));
    // A second bank message of the same price is another purchase, not a second duplicate.
    assert.equal((await bank('UBER *TRIP','11.75','2026-10-13T21:33:00Z')).state,'pending');
    // Bank message pending first; booking it closes the later notification's review.
    const early=await bank('YETTEL D.O.O. BEOGRAD','7.40','2026-10-13T22:00:07Z');
    assert.equal(early.state,'pending');
    const late=await notify('Yettel','7.40','2026-10-13T22:00:00Z');
    assert.equal(late.state,'pending');
    await rpc(owner,'mora_review_capture',[h,early.id,booked(early.id,'YETTEL D.O.O. BEOGRAD',7.4,'2026-10-13T22:00:07Z')]);
    assert((await rpc(member,'mora_list_capture_duplicates',[h])).some(c=>c.id===late.id && c.transaction_id===early.id));
    assert(!(await rpc(member,'mora_list_pending',[h])).some(c=>c.id===late.id));
    // Different merchant, price or time stays a separate purchase.
    for(const [merchant,amount,when] of [['Lyft','11.75',bankAt],['UBER *EATS','11.76',bankAt],['UBER *EATS','11.75','2026-10-13T21:40:00Z']]) {
      assert.equal((await bank(merchant,amount,when)).state,'pending');
    }
  });
  await check('manual review rates preserve provenance and validate converted amounts',async()=>{
    const phone=await rpc(owner,'mora_create_phone_token',[h,eurAccount,'Manual rate test']);
    const received=await rpc(anon,'mora_capture_wallet_review',[phone.token,uuid(),'10','USD','Manual FX',date,'']);
    const tx={id:uuid(),date,merchant:'Manual FX',amount:-9,accountID:eurAccount,kind:'expense',note:'',tags:[],
      conversion:{originalAmount:-10,originalCurrency:'USD',accountCurrency:'EUR',rate:0.9,date,provider:'Manual'}};
    await assert.rejects(()=>rpc(owner,'mora_review_capture',[h,received.id,{...tx,amount:-10}]));
    await assert.rejects(()=>rpc(owner,'mora_review_capture',[h,received.id,{...tx,conversion:{...tx.conversion,rate:0}}]));
    const booked=await rpc(owner,'mora_review_capture',[h,received.id,tx]);
    assert.equal(booked.snapshot.transactions.find(t=>t.id.toLowerCase()===received.id).conversion.provider,'Manual');
  });
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261128001502_wallet_capture_sources_and_consistent_precision.sql'),'utf8'));
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261128002038_wallet_legacy_source_recovery.sql'),'utf8'));
  await check('explicit capture sources reconcile Wallet Transaction and bank notifications across routed accounts',async()=>{
    const phone=await rpc(owner,'mora_create_phone_token',[h,eurAccount,'Source test']);
    const when='2026-11-24T18:40:22Z';
    const send=(source,merchant,amount,at=when,card=source==='wallet_transaction'?'Visa Debit':'Bank app ··5109')=>
      rpc(anon,'mora_capture_payment_from_source',[phone.token,uuid(),amount,'USD',merchant,at,card,source]);
    const reviewed=(merchant,amount,at=when)=>({id:uuid(),date:at,merchant,amount:-amount*0.9,accountID:eurAccount,kind:'expense',note:'',tags:[],
      conversion:{originalAmount:-amount,originalCurrency:'USD',accountCurrency:'EUR',rate:0.9,date:at,provider:'Visa'}});
    const wallet=await send('wallet_transaction','Metropolitan Transportation Authority','3');
    await rpc(owner,'mora_review_capture',[h,wallet.id,reviewed('Metropolitan Transportation Authority',3)]);
    const before=(await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length;
    const bank=await send('bank_notification','MTA*NYCT PAYGO NEW YORK','3','2026-11-24T18:40:37Z');
    assert.equal(bank.state,'duplicate');
    assert.equal((await rpc(owner,'mora_get_household',[h])).snapshot.transactions.length,before);
    assert((await rpc(member,'mora_list_capture_duplicates',[h])).some(c=>c.id===bank.id && c.transaction_id===wallet.id));
    // Another event from the same channel is not swallowed by the earlier pair.
    assert.equal((await send('bank_notification','MTA*NYCT PAYGO NEW YORK','3')).state,'pending');
    const other=await rpc(owner,'mora_create_phone_token',[h,eurAccount,'Other phone']);
    assert.equal((await rpc(anon,'mora_capture_payment_from_source',[other.token,uuid(),'3','USD','MTA*NYCT PAYGO NEW YORK',when,'Other card','bank_notification'])).state,'pending');
    // Reverse order, including the different PATH processor and display names.
    const at='2026-11-24T19:00:00Z';
    const early=await send('bank_notification','PATH TAPP PAYGO CP JERSEY CITY','3.25',at);
    const late=await send('wallet_transaction','Port Authority of New York & New Jersey','3.25',at);
    await rpc(owner,'mora_review_capture',[h,late.id,{...reviewed('Port Authority of New York & New Jersey',3.25,at),amount:-2.93}]);
    assert((await rpc(owner,'mora_list_capture_duplicates',[h])).some(c=>c.id===early.id && c.transaction_id===late.id));
    const snapshot=(await rpc(owner,'mora_get_household',[h])).snapshot;
    await rpc(member,'mora_review_capture',[h,early.id,reviewed('Do not append stale review',100,at)]);
    assert.deepEqual((await rpc(owner,'mora_get_household',[h])).snapshot,snapshot);
    await denied(()=>rpc(anon,'mora_capture_payment_from_source',['0'.repeat(64),uuid(),'3','USD','MTA',when,'Card','wallet_transaction']));
    await assert.rejects(()=>send('invalid','Store','3'));
    await denied(()=>rpc(owner,'mora_currency_decimals',['RSD']));
  });
  await check('RSD conversion uses two ISO minor units and rejects display-rounded whole dinars',async()=>{
    assert.deepEqual((await admin.query(`select public.mora_currency_decimals(c) units from unnest(array['RSD','EUR','JPY','KWD','CLF']) c`)).rows.map(r=>r.units),[2,2,0,3,4]);
    const rsd=uuid().toUpperCase();
    let current=await rpc(owner,'mora_get_household',[h]);
    current.snapshot.accounts.push({id:rsd,name:'RSD precision',currency:'RSD',kind:'checking',openingBalance:0,color:'green',archived:false});
    assert.equal(await rpc(owner,'mora_save_household',[h,current.version,current.snapshot]),true);
    const phone=await rpc(owner,'mora_create_phone_token',[h,rsd,'RSD precision']);
    const capture=await rpc(anon,'mora_capture_payment_from_source',[phone.token,uuid(),'3','USD','Precision store',date,'','wallet_transaction']);
    const transaction={id:uuid(),date,merchant:'Precision store',amount:-322.43,accountID:rsd,kind:'expense',note:'',tags:[],
      conversion:{originalAmount:-3,originalCurrency:'USD',accountCurrency:'RSD',rate:107.477244,date,provider:'Visa'}};
    await assert.rejects(()=>rpc(owner,'mora_review_capture',[h,capture.id,{...transaction,amount:-322}]));
    const result=await rpc(owner,'mora_review_capture',[h,capture.id,transaction]);
    assert.equal(result.snapshot.transactions.find(t=>t.id.toLowerCase()===capture.id).amount,-322.43);
  });
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261201120000_one_purchase_many_sources.sql'),'utf8'));
  await check('waiting captures of one purchase from different automations collapse into one review',async()=>{
    const phone=await rpc(owner,'mora_create_phone_token',[h,eurAccount,'Pending pair']);
    const at='2026-11-30T21:12:00Z';
    const pending=async()=>(await rpc(member,'mora_list_pending',[h])).map(c=>c.id);
    const wallet=await rpc(anon,'mora_capture_payment_from_source',[phone.token,uuid(),'$13.08','USD','Wholefds Usq 101 4 Union',at,'Wise Card','wallet_transaction']);
    assert.equal(wallet.state,'pending');
    const note=await rpc(anon,'mora_capture_wallet_review',[phone.token,uuid(),'$13.08','USD','Whole Foods Market','2026-11-30T21:12:40Z','Raiffeisen banka']);
    assert.equal(note.state,'duplicate');
    assert((await pending()).includes(wallet.id) && !(await pending()).includes(note.id));
    // Not in the journal until the survivor is booked.
    assert(!(await rpc(member,'mora_list_capture_duplicates',[h])).some(c=>c.id===note.id));
    await rpc(owner,'mora_review_capture',[h,wallet.id,{id:uuid(),date:at,merchant:'Whole Foods',amount:-11.77,accountID:eurAccount,kind:'expense',note:'',tags:[],
      conversion:{originalAmount:-13.08,originalCurrency:'USD',accountCurrency:'EUR',rate:0.9,date:at,provider:'Visa'}}]);
    assert((await rpc(member,'mora_list_capture_duplicates',[h])).some(c=>c.id===note.id && c.transaction_id===wallet.id));
    // A different price is a different purchase.
    assert.equal((await rpc(anon,'mora_capture_wallet_review',[phone.token,uuid(),'$13.09','USD','Whole Foods Market',at,'Raiffeisen banka'])).state,'pending');
  });
  await check('a capture that can be booked wins over a new card and dismissing the survivor dismisses its duplicate',async()=>{
    const phone=await rpc(owner,'mora_create_phone_token',[h,eurAccount,'Ready wins']);
    const at='2026-11-30T22:00:00Z';
    const sms=await rpc(anon,'mora_capture_payment_from_source',[phone.token,uuid(),'4,20 EUR','EUR','BAKERY HOBOKEN',at,'Bank ··1111','bank_sms']);
    assert.equal(sms.state,'pending');
    const card=await rpc(member,'mora_configure_wallet_card',[h,null,phone.id,'Linked Visa',eurAccount,[]]);
    assert((await rpc(member,'mora_list_wallet_cards',[h])).some(c=>c.id===card && c.account_id===eurAccount.toLowerCase()));
    const wallet=await rpc(anon,'mora_capture_payment_from_source',[phone.token,uuid(),'4.20','EUR','Bakery',
      '2026-11-30T22:03:00Z','Linked Visa','wallet_transaction']);
    assert.equal(wallet.state,'recorded');
    const duplicates=await rpc(member,'mora_list_capture_duplicates',[h]);
    assert(duplicates.some(c=>c.id===sms.id && c.transaction_id),'the SMS is the duplicate of the booked Wallet purchase');
    // Dismissing a survivor that still waits also dismisses its duplicate.
    const first=await rpc(anon,'mora_capture_payment_from_source',[phone.token,uuid(),'7','USD','Kiosk',at,'Unknown A','wallet_transaction']);
    const second=await rpc(anon,'mora_capture_payment_from_source',[phone.token,uuid(),'7','USD','KIOSK 12',at,'Unknown B ··2222','bank_notification']);
    assert.equal(second.state,'duplicate');
    await rpc(member,'mora_resolve_capture',[h,first.id,eurAccount,'7','Kiosk',true]);
    assert.equal((await admin.query('select state from public.mora_captures where id=$1',[second.id])).rows[0].state,'dismissed');
  });
  await check('a Wallet notification of a linked card is booked without review',async()=>{
    const phone=await rpc(owner,'mora_create_phone_token',[h,eurAccount,'Linked notification']);
    await rpc(member,'mora_configure_wallet_card',[h,null,phone.id,'Issuer bank',eurAccount,[]]);
    const same=await rpc(anon,'mora_capture_wallet_review',[phone.token,uuid(),'€2.50','EUR','Cafe Linked','2026-11-30T23:00:00Z','Issuer bank']);
    assert.equal(same.state,'recorded');
    const foreign=await rpc(anon,'mora_capture_wallet_review',[phone.token,uuid(),'$5.00','USD','Shop Linked','2026-11-30T23:30:00Z','Issuer bank']);
    assert.equal(foreign.state,'pending');
    const listed=(await rpc(member,'mora_list_pending',[h])).find(c=>c.id===foreign.id);
    assert.equal(listed.reason,'Валюта покупки отличается от валюты счета');
    assert.equal(listed.card_linked,true);
    assert.equal(listed.review_account_id,eurAccount.toLowerCase());
    await denied(()=>rpc(anon,'mora_configure_wallet_card',[h,null,phone.id,'X',eurAccount,[]]));
  });
  // Old-style links made before the route migration: a main account and an RSD account.
  const addAccount=async(name,currency)=>{
    const id=uuid().toUpperCase();
    const current=await rpc(owner,'mora_get_household',[h]);
    current.snapshot.accounts.push({id,name,currency,kind:'checking',openingBalance:0,color:'green',archived:false});
    assert.equal(await rpc(owner,'mora_save_household',[h,current.version,current.snapshot]),true);
    return id;
  };
  const routeEur=await addAccount('Route EUR','EUR'), routeRsd=await addAccount('Route RSD','RSD'), routeUsd=await addAccount('Route USD','USD');
  const routePhone=await rpc(owner,'mora_create_phone_token',[h,routeEur,'Routes']);
  const routeSend=(amount,currency,card='Raiffeisen ··5109',source='bank_sms',merchant='Shop '+uuid().slice(0,6))=>
    rpc(anon,'mora_capture_payment_from_source',[routePhone.token,uuid(),amount,currency,merchant,'2026-12-01T10:00:00Z',card,source]);
  await routeSend('1','EUR');
  const oldCard=(await rpc(owner,'mora_list_wallet_cards',[h])).find(c=>c.token_id===routePhone.id);
  await rpc(owner,'mora_link_wallet_card',[h,oldCard.id,routeEur]);
  await rpc(owner,'mora_set_wallet_card_accounts',[h,oldCard.id,[routeRsd]]);
  const waitingUsd=await routeSend('5','USD');
  assert.equal(waitingUsd.state,'pending','the old main account converted USD');
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261201200000_card_currency_routes.sql'),'utf8'));
  await check('existing card links become routes per currency and other currencies ask once',async()=>{
    const card=(await rpc(owner,'mora_list_wallet_cards',[h])).find(c=>c.id===oldCard.id);
    assert.deepEqual(card.routes,[{currency:'EUR',account_id:routeEur.toLowerCase()},{currency:'RSD',account_id:routeRsd.toLowerCase()}]);
    assert.equal(card.account_id,null);
    const waiting=(await rpc(owner,'mora_list_pending',[h])).find(c=>c.id===waitingUsd.id);
    assert.equal(waiting.reason,'Новая карта или валюта: выберите счёт');
    assert.equal(waiting.card_linked,false);
    assert.equal((await routeSend('2','EUR')).state,'recorded');
    assert.equal((await routeSend('300','RSD')).state,'recorded');
    const live=(await admin.query(`select proname from pg_proc p join pg_namespace n on n.oid=p.pronamespace
      where n.nspname='public' and prosrc ~ '(mora_card_account|mora_wallet_card_accounts|mora_set_wallet_card_accounts|mora_configure_wallet_card|w\\.account_id|v_linked)'`)).rows;
    assert.deepEqual(live,[],'no live function uses the removed card accounts');
  });
  await check('each card label and currency is linked to its own account',async()=>{
    // USD from the same card goes to an account chosen for USD; the pending one follows.
    await denied(()=>rpc(anon,'mora_set_wallet_route',[h,oldCard.id,null,null,'USD',routeUsd]));
    await assert.rejects(()=>rpc(owner,'mora_set_wallet_route',[h,oldCard.id,null,null,'',routeUsd]));
    await rpc(member,'mora_set_wallet_route',[h,oldCard.id,null,null,'usd',routeUsd]);
    const moved=(await admin.query('select account_id,reason from public.mora_captures where id=$1',[waitingUsd.id])).rows[0];
    assert.equal(moved.account_id,routeUsd.toLowerCase()); assert.equal(moved.reason,null);
    assert.equal((await routeSend('6','USD')).state,'recorded');
    // A currency linked to an account in another currency is converted by the app.
    await rpc(member,'mora_set_wallet_route',[h,oldCard.id,null,null,'HUF',routeEur]);
    const hufID=(await routeSend('1000','HUF')).id;
    const huf=(await rpc(owner,'mora_list_pending',[h])).find(c=>c.id===hufID);
    assert.equal(huf.reason,'Валюта покупки отличается от валюты счета'); assert.equal(huf.card_linked,true);
    // Unlinking a currency asks again.
    await rpc(member,'mora_set_wallet_route',[h,oldCard.id,null,null,'HUF',null]);
    assert.equal((await rpc(owner,'mora_list_pending',[h])).find(c=>c.id===huf.id).reason,'Новая карта или валюта: выберите счёт');
    // A label not sent yet is created for the phone key, so a bank message is routed before it is sent.
    const created=await rpc(member,'mora_set_wallet_route',[h,null,routePhone.id,'Moja mBanka ··5109','EUR',routeEur]);
    assert((await rpc(owner,'mora_list_wallet_cards',[h])).some(c=>c.id===created && c.card==='Moja mBanka ··5109'));
    assert.equal((await routeSend('3','EUR','Moja mBanka ··5109','bank_notification')).state,'recorded');
    // An unknown currency cannot be linked: it waits for the currency, not as a new card.
    const unknown=await routeSend('4','','Raiffeisen ··5109');
    assert.equal((await rpc(owner,'mora_list_pending',[h])).find(c=>c.id===unknown.id).reason,'Не получена валюта покупки');
  });
  await check('reviewing a new pair remembers the account for that currency only',async()=>{
    const fresh=await routeSend('7','GBP','Wise Card','wallet_transaction');
    const at='2026-12-01T10:00:00Z';
    await rpc(owner,'mora_review_capture',[h,fresh.id,{id:uuid(),date:at,merchant:'Shop',amount:-8.1,accountID:routeEur,kind:'expense',note:'',tags:[],
      conversion:{originalAmount:-7,originalCurrency:'GBP',accountCurrency:'EUR',rate:1.157142857,date:at,provider:'Visa'}}]);
    const wise=(await rpc(owner,'mora_list_wallet_cards',[h])).find(c=>c.card==='Wise Card' && c.token_id===routePhone.id);
    assert.deepEqual(wise.routes,[{currency:'GBP',account_id:routeEur.toLowerCase()}]);
    assert.equal((await routeSend('9','EUR','Wise Card','wallet_transaction')).state,'pending','EUR from the same card still asks');
    // A Wallet notification of a linked pair is booked; another currency waits.
    await rpc(member,'mora_set_wallet_route',[h,null,routePhone.id,'Issuer Route','EUR',routeEur]);
    const notify=(amount)=>rpc(anon,'mora_capture_wallet_review',[routePhone.token,uuid(),amount,'','Cafe '+uuid().slice(0,6),'2026-12-01T12:00:00Z','Issuer Route']);
    assert.equal((await notify('€2.00')).state,'recorded');
    assert.equal((await notify('$2.00')).state,'pending');
    // Older clients linking a whole card link its currency and those of waiting purchases.
    const legacy=(await rpc(owner,'mora_list_wallet_cards',[h])).find(c=>c.card==='Issuer Route');
    assert.equal(await rpc(owner,'mora_link_wallet_card',[h,legacy.id,routeUsd]),1);
    assert.deepEqual((await rpc(owner,'mora_list_wallet_cards',[h])).find(c=>c.id===legacy.id).routes.map(r=>r.currency),['EUR','USD']);
  });

  // Cross-account review uses a separate synthetic household. No real data or network.
  const crossUsd=uuid().toUpperCase(), crossEur=uuid().toUpperCase(), crossThird=uuid().toUpperCase();
  const crossSnapshot={...snapshot,schemaVersion:5,transactions:[],imports:[],accounts:[
    {id:crossUsd,name:'Wise Card',currency:'USD',kind:'checking',openingBalance:20,color:'green',archived:false},
    {id:crossEur,name:'Raiffeisen EUR',currency:'EUR',kind:'checking',openingBalance:100,color:'green',archived:false,conversionFeePercent:1},
    {id:crossThird,name:'Third USD',currency:'USD',kind:'checking',openingBalance:50,color:'green',archived:false}
  ]};
  const crossHouse=await rpc(owner,'mora_create_household',['Cross-account fixture',crossSnapshot]);
  const crossH=crossHouse.household_id;
  await rpc(member,'mora_join_household',[await rpc(owner,'mora_create_invitation',[crossH])]);
  const crossPhone=await rpc(owner,'mora_create_phone_token',[crossH,crossUsd,'Test iPhone 13 mini']);
  for(const [card,account] of [['Wise',crossUsd],['Raif',crossEur],['Raif notification',crossEur],['Third',crossThird]]) {
    await rpc(owner,'mora_set_wallet_route',[crossH,null,crossPhone.id,card,'USD',account]);
  }
  const crossSend=(card,source='wallet_transaction',merchant='Wholefds Usq 10162',amount='$13.08',at='2026-11-30T21:12:12Z',phone=crossPhone)=>
    rpc(anon,'mora_capture_payment_from_source',[phone.token,uuid(),amount,'USD',merchant,at,card,source]);
  const crossPending=()=>rpc(owner,'mora_list_pending',[crossH]);
  const crossLedger=async()=>(await rpc(owner,'mora_get_household',[crossH])).snapshot;
  const crossTx=(id,merchant='Wholefds Usq 10162',account=crossEur)=>({
    id:id.toUpperCase(),date:'2026-11-30T21:12:27Z',merchant,amount:-12.09,accountID:account,kind:'expense',note:'Test purchase',tags:[],
    conversion:{originalAmount:-13.08,originalCurrency:'USD',accountCurrency:'EUR',rate:0.915330892,bankFeePercent:1,date:'2026-11-30T21:12:27Z',provider:'Visa'}
  });
  const historicalWise=await crossSend('Wise','legacy');
  const historicalRaif=await crossSend('Raif','wallet_transaction','Wholefds Usq 101 4 Union','$13.08','2026-11-30T21:12:27Z');
  await rpc(owner,'mora_review_capture',[crossH,historicalRaif.id,crossTx(historicalRaif.id)]);
  assert.equal((await crossLedger()).transactions.length,2);
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261203020000_cross_account_duplicate_review.sql'),'utf8'));
  const conflictOf=async(id)=>(await crossPending()).find(c=>c.potential_duplicate?.candidates.some(o=>o.id===id))?.potential_duplicate;
  const resolveCross=(g,keep,transactions=[],client=owner)=>rpc(client,'mora_resolve_capture_conflict',[crossH,g.id,g.revision,keep,keep===null,JSON.stringify(transactions)]);
  await check('existing legacy Wise and converted Raiffeisen become one question without deleting either expense',async()=>{
    const g=await conflictOf(historicalWise.id);
    assert(g); assert.equal(g.candidates.length,2);
    assert.deepEqual(g.candidates.map(c=>c.account_id).sort(),[crossUsd.toLowerCase(),crossEur.toLowerCase()].sort());
    assert(g.candidates.every(c=>c.currency==='USD' && c.transaction));
    assert.equal((await crossLedger()).transactions.length,2);
    assert.equal((await crossPending()).filter(c=>c.potential_duplicate?.id===g.id).length,1);
    assert.equal((await rpc(member,'mora_list_pending',[crossH])).find(c=>c.potential_duplicate?.id===g.id).potential_duplicate.revision,g.revision);
    const before=JSON.stringify(await crossLedger());
    await assert.rejects(()=>rpc(member,'mora_review_capture',[crossH,historicalWise.id,crossTx(historicalWise.id)]));
    assert.equal(JSON.stringify(await crossLedger()),before,'an older client cannot resolve the question by booking');
    await resolveCross(g,historicalRaif.id);
    const remaining=(await crossLedger()).transactions;
    assert.equal(remaining.length,1); assert.equal(remaining[0].id.toLowerCase(),historicalRaif.id);
    assert.equal(remaining[0].amount,-12.09); assert.equal(remaining[0].conversion.bankFeePercent,1);
    assert.equal(await conflictOf(historicalWise.id),undefined);
    // A retry or a different device cannot reverse the first committed decision.
    await resolveCross(g,historicalWise.id,[],member);
    assert.equal((await crossLedger()).transactions.length,1);
    assert.equal((await crossLedger()).transactions[0].id.toLowerCase(),historicalRaif.id);
  });
  let liveWise,liveRaif,liveGroup;
  await check('new same-price same-merchant purchases on two accounts wait even with a legacy source',async()=>{
    liveWise=await crossSend('Wise','legacy','Corner Shop');
    liveRaif=await crossSend('Raif','wallet_transaction','Corner Shop','$13.08','2026-11-30T21:12:27Z');
    assert.equal(liveWise.state,'recorded'); assert.equal(liveRaif.state,'pending');
    liveGroup=await conflictOf(liveRaif.id); assert(liveGroup);
    const row=(await crossPending()).find(c=>c.potential_duplicate?.id===liveGroup.id);
    assert.equal(row.account_id,'00000000-0000-0000-0000-000000000000','old clients cannot auto-book an unselected account');
    assert.equal((await crossLedger()).transactions.filter(t=>t.merchant==='Corner Shop').length,1);
    assert.equal((await rpc(owner,'mora_get_status',[crossH])).pending_count,(await crossPending()).length);
    const note=await crossSend('Raif notification','wallet_notification','Corner Shop','$13.08','2026-11-30T21:12:35Z');
    assert.equal(note.state,'duplicate','a third notification of the same Raiffeisen account stays a duplicate');
    assert.equal((await conflictOf(liveRaif.id)).candidates.length,2,'two accounts produce exactly two choices');
  });
  await check('old review/dismiss paths and route changes cannot silently clear an unresolved question',async()=>{
    await assert.rejects(()=>rpc(member,'mora_review_capture',[crossH,liveRaif.id,crossTx(liveRaif.id,'Corner Shop')]));
    await assert.rejects(()=>rpc(member,'mora_resolve_capture',[crossH,liveRaif.id,crossEur,'13.08','Corner Shop',true]));
    await rpc(member,'mora_set_wallet_route',[crossH,null,crossPhone.id,'Raif','USD',crossEur]);
    assert(await conflictOf(liveRaif.id));
  });
  await check('an invalid quote rolls the entire decision back and keeps the first expense',async()=>{
    const invalid=crossTx(liveRaif.id,'Corner Shop'); invalid.amount=-12.10;
    const before=JSON.stringify(await crossLedger());
    await assert.rejects(()=>resolveCross(liveGroup,liveRaif.id,[invalid]));
    assert.equal(JSON.stringify(await crossLedger()),before);
    assert(await conflictOf(liveRaif.id));
    await assert.rejects(()=>resolveCross(liveGroup,uuid()));
    await assert.rejects(()=>resolveCross(liveGroup,liveRaif.id,[]));
  });
  await check('choosing the unbooked Raiffeisen converts once and removes the declined Wise expense',async()=>{
    await resolveCross(liveGroup,liveRaif.id,[crossTx(liveRaif.id,'Corner Shop')]);
    const rows=(await crossLedger()).transactions.filter(t=>t.merchant==='Corner Shop');
    assert.equal(rows.length,1);assert.equal(rows[0].amount,-12.09);assert.equal(rows[0].accountID,crossEur);
    const duplicates=await rpc(member,'mora_list_capture_duplicates',[crossH]);
    assert(duplicates.some(c=>c.id===liveWise.id && c.transaction_id===liveRaif.id));
    assert(duplicates.some(c=>c.merchant==='Corner Shop' && c.id!==liveWise.id && c.transaction_id===liveRaif.id));
  });
  await check('reverse arrival order holds two unbooked accounts and choosing Wise needs no EUR quote',async()=>{
    const raif=await crossSend('Raif','wallet_transaction','Reverse Shop');
    const wise=await crossSend('Wise','wallet_transaction','Reverse Shop','$13.08','2026-11-30T21:12:27Z');
    assert.equal(raif.state,'pending');assert.equal(wise.state,'pending');
    const g=await conflictOf(wise.id);
    const tx={id:wise.id,date:'2026-11-30T21:12:27Z',merchant:'Reverse Shop',amount:-13.08,accountID:crossUsd,kind:'expense',note:'',tags:[]};
    await resolveCross(g,wise.id,[tx]);
    assert.equal((await crossLedger()).transactions.filter(t=>t.merchant==='Reverse Shop').length,1);
  });
  await check('keep all records real separate purchases and does not reopen them on later updates',async()=>{
    const wise=await crossSend('Wise','wallet_transaction','Two Real Purchases');
    const raif=await crossSend('Raif','bank_sms','Two Real Purchases','$13.08','2026-11-30T21:12:27Z');
    const g=await conflictOf(raif.id);assert(g);
    await resolveCross(g,null,[crossTx(raif.id,'Two Real Purchases')]);
    assert.equal((await crossLedger()).transactions.filter(t=>t.merchant==='Two Real Purchases').length,2);
    await admin.query('update public.mora_captures set merchant=merchant where id=any($1::uuid[])',[[wise.id,raif.id]]);
    assert.equal(await conflictOf(wise.id),undefined);
  });
  await check('different amount, merchant, currency, phone or time and same-account repeated taps are preserved',async()=>{
    const first=await crossSend('Wise','wallet_transaction','No False Match');
    const variants=[
      await crossSend('Raif','wallet_transaction','No False Match','$13.09'),
      await crossSend('Raif','wallet_transaction','Different Merchant'),
      await crossSend('Raif','wallet_transaction','No False Match','$13.08','2026-11-30T21:20:00Z'),
      await crossSend('Wise','wallet_transaction','No False Match'),
    ];
    for(const item of [first,...variants]) assert.equal(await conflictOf(item.id),undefined);
    const other=await rpc(owner,'mora_create_phone_token',[crossH,crossEur,'Other iPhone']);
    await rpc(owner,'mora_set_wallet_route',[crossH,null,other.id,'Raif','USD',crossEur]);
    const separate=await crossSend('Raif','wallet_transaction','No False Match','$13.08','2026-11-30T21:12:12Z',other);
    assert.equal(await conflictOf(separate.id),undefined);
    await rpc(owner,'mora_set_wallet_route',[crossH,null,crossPhone.id,'Third','EUR',crossEur]);
    const euro=await rpc(anon,'mora_capture_payment_from_source',[crossPhone.token,uuid(),'13.08','EUR','No False Match','2026-11-30T21:12:12Z','Third','wallet_transaction']);
    assert.equal(await conflictOf(euro.id),undefined);
  });
  await check('a third account updates one shared question and rejects a stale open form',async()=>{
    await crossSend('Wise','wallet_transaction','Three Accounts');
    const raif=await crossSend('Raif','wallet_transaction','Three Accounts');
    const stale=await conflictOf(raif.id);
    const third=await crossSend('Third','wallet_transaction','Three Accounts');
    const fresh=await conflictOf(third.id);
    assert.equal(fresh.id,stale.id);assert.equal(fresh.candidates.length,3);assert(fresh.revision>stale.revision);
    await assert.rejects(()=>resolveCross(stale,raif.id,[crossTx(raif.id,'Three Accounts')]));
    assert.equal((await crossPending()).filter(c=>c.potential_duplicate?.id===fresh.id).length,1);
    await resolveCross(fresh,raif.id,[crossTx(raif.id,'Three Accounts')]);
    assert.equal((await crossLedger()).transactions.filter(t=>t.merchant==='Three Accounts').length,1);
  });
  await check('two devices choosing different accounts concurrently commit one decision',async()=>{
    const wise=await crossSend('Wise','wallet_transaction','Concurrent Choice');
    const raif=await crossSend('Raif','bank_notification','Concurrent Choice');
    const g=await conflictOf(raif.id);
    await Promise.all([resolveCross(g,raif.id,[crossTx(raif.id,'Concurrent Choice')],owner),resolveCross(g,wise.id,[],member)]);
    assert.equal((await crossLedger()).transactions.filter(t=>t.merchant==='Concurrent Choice').length,1);
    assert.equal(await conflictOf(raif.id),undefined);
  });
  await check('late completion also becomes a shared question before automatic booking',async()=>{
    const wise=await crossSend('Wise','wallet_transaction','');
    const raif=await crossSend('Raif','wallet_transaction','LateCompletion');
    assert.equal(await conflictOf(raif.id),undefined);
    await admin.query('update public.mora_captures set merchant=$2 where id=$1',[wise.id,'LateCompletion']);
    const g=await conflictOf(wise.id);assert(g);assert.equal(g.candidates.length,2);
    const tx={id:wise.id,date:'2026-11-30T21:12:12Z',merchant:'LateCompletion',amount:-13.08,accountID:crossUsd,kind:'expense',note:'',tags:[]};
    await resolveCross(g,wise.id,[tx]);
    assert.equal((await crossLedger()).transactions.filter(t=>t.merchant==='LateCompletion').length,1);
  });
  await check('household isolation protects conflict details and decisions; phone tokens cannot resolve them',async()=>{
    const wise=await crossSend('Wise','wallet_transaction','Isolated Choice');
    const raif=await crossSend('Raif','wallet_transaction','Isolated Choice');
    const g=await conflictOf(raif.id);
    await denied(()=>rpc(outsider,'mora_list_pending',[crossH]));
    await denied(()=>resolveCross(g,wise.id,[],outsider));
    await denied(()=>resolveCross(g,wise.id,[],anon));
    await denied(()=>owner.query('select * from public.mora_capture_conflicts'));
    await denied(()=>rpc(owner,'mora_detect_capture_conflict',[null,null]));
    await resolveCross(g,wise.id);
  });

  const emptyBefore = await rpc(anon,'mora_capture_payment_from_source',[crossPhone.token,uuid(),'','','','2026-11-30T21:12:12Z','Empty Card','wallet_transaction']);
  const merchantBefore = await rpc(anon,'mora_capture_payment_from_source',[crossPhone.token,uuid(),'','','Known merchant','2026-11-30T21:12:12Z','Empty Card','wallet_transaction']);
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261206024056_skip_empty_wallet_captures.sql'),'utf8'));
  await check('only completely empty Wallet events are silently skipped',async()=>{
    assert(!(await crossPending()).some(c=>c.id===emptyBefore.id));
    assert((await crossPending()).some(c=>c.id===merchantBefore.id));
    const count=(await admin.query('select count(*)::int n from public.mora_captures')).rows[0].n;
    for (const source of ['legacy','wallet_transaction','wallet_notification']) {
      const result=await rpc(anon,'mora_capture_payment_from_source',[crossPhone.token,uuid(),'','','','2026-11-30T21:12:12Z','Empty Card',source]);
      assert.equal(result.state,'skipped');
    }
    const notification=await rpc(anon,'mora_capture_wallet_review',[crossPhone.token,uuid(),'','','','2026-11-30T21:12:12Z','Unknown card']);
    assert.equal(notification.state,'skipped');
    assert.equal((await admin.query('select count(*)::int n from public.mora_captures')).rows[0].n,count);
    const withMerchant=await rpc(anon,'mora_capture_wallet_review',[crossPhone.token,uuid(),'','','Known merchant','2026-11-30T21:12:12Z','Unknown card']);
    assert.equal(withMerchant.state,'pending');
    const withAmount=await rpc(anon,'mora_capture_payment_from_source',[crossPhone.token,uuid(),'3','USD','','2026-11-30T21:12:12Z','Unknown card','wallet_transaction']);
    assert.equal(withAmount.state,'pending');
    await denied(()=>rpc(anon,'mora_capture_payment_from_source',['0'.repeat(64),uuid(),'','','','2026-11-30T21:12:12Z','Empty Card','wallet_transaction']));
  });

  const merchantOnlyBefore = await rpc(anon,'mora_capture_payment_from_source',[crossPhone.token,uuid(),'','','K1 Grocery','2026-11-30T21:12:12Z','Empty Card','wallet_transaction']);
  const bankWithoutAmount = await rpc(anon,'mora_capture_payment_from_source',[crossPhone.token,uuid(),'','','Bank merchant','2026-11-30T21:12:12Z','Bank ··1234','bank_sms']);
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261210230000_skip_wallet_captures_without_amount.sql'),'utf8'));
  await check('Wallet events without a positive amount stay out of review',async()=>{
    assert(!(await crossPending()).some(c=>c.id===merchantOnlyBefore.id),'existing merchant-only Wallet entry is dismissed');
    assert((await crossPending()).some(c=>c.id===bankWithoutAmount.id),'bank messages keep their review');
    const count=(await admin.query('select count(*)::int n from public.mora_captures')).rows[0].n;
    for (const [amount,source] of [['','wallet_transaction'],['0','wallet_transaction'],['$0.00','legacy'],['-5','wallet_notification']]) {
      const result=await rpc(anon,'mora_capture_payment_from_source',[crossPhone.token,uuid(),amount,'','Namkyum Eom','2026-11-30T21:12:12Z','Empty Card',source]);
      assert.equal(result.state,'skipped',`${source} ${amount}`);
    }
    const review=await rpc(anon,'mora_capture_wallet_review',[crossPhone.token,uuid(),'','','Known merchant','2026-11-30T21:12:12Z','Unknown card']);
    assert.equal(review.state,'skipped');
    assert.equal((await admin.query('select count(*)::int n from public.mora_captures')).rows[0].n,count);
    const priced=await rpc(anon,'mora_capture_payment_from_source',[crossPhone.token,uuid(),'$4.20','','K1 Grocery','2026-11-30T21:12:12Z','Empty Card','wallet_transaction']);
    assert.notEqual(priced.state,'skipped');
    await denied(()=>rpc(anon,'mora_capture_payment_from_source',['0'.repeat(64),uuid(),'','','','2026-11-30T21:12:12Z','Empty Card','wallet_transaction']));
  });

  const beforeProcessorMigration=await crossLedger();
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261211041500_wallet_processor_merchant_identity.sql'),'utf8'));
  assert.deepEqual(await crossLedger(),beforeProcessorMigration,'processor migration leaves historical financial data unchanged');
  await check('known star-delimited processors normalize before merchant matching and transit aliases',async()=>{
    for (const prefix of ['SPO*','spo * ', ' SQ* ', 'TST*', 'PAYPAL*', 'SP*']) {
      assert.equal(await rpc(admin,'mora_merchant_identity',[prefix+'Hybridcoffee-Theheigh']),'Hybridcoffee-Theheigh');
      assert.equal(await rpc(admin,'mora_merchant_names_match',[
        await rpc(admin,'mora_merchant_identity',[prefix+'Hybridcoffee-Theheigh']), 'Hybrid Coffee & Kitchen']),true);
    }
    // Unknown processors and ordinary merchant names must retain their identity.
    // The existing matcher can still match a shared word such as 'Coffee'.
    for (const name of ['Spokane Coffee','SPO Coffee','Unknown* Hybridcoffee']) {
      assert.equal(await rpc(admin,'mora_merchant_identity',[name]),name);
    }
    for (const name of ['SPO* Different Bakery','Unknown* Hybridcoffee','Spo*']) {
      assert.equal(await rpc(admin,'mora_merchant_names_match',[
        await rpc(admin,'mora_merchant_identity',[name]), 'Hybrid Coffee & Kitchen']),false);
    }
    assert.equal(await rpc(admin,'mora_merchant_identity',['Spo*']),'');
    assert.equal(await rpc(admin,'mora_merchant_identity',['SQ* MTA*NYCT PAYGO']),'mta nyct');
    assert.equal(await rpc(admin,'mora_merchant_identity',['SPO* PATH TAPP PAYGO']),'path tapp');
    await denied(()=>rpc(anon,'mora_merchant_identity',['SPO* Hybridcoffee']));
    await denied(()=>rpc(owner,'mora_merchant_identity',['SPO* Hybridcoffee']));
  });
  const hybridAt='2026-12-10T20:46:35Z';
  const hybridName='SPO* Hybridcoffee-Theheigh', hybridDisplay='Hybrid Coffee & Kitchen';
  const hybridPhone=async(h)=>{
    const phone=await rpc(owner,'mora_create_phone_token',[h,crossEur,'Processor regression']);
    for(const card of ['Card descriptor','Issuer notification','SMS']) {
      await rpc(owner,'mora_set_wallet_route',[h,null,phone.id,card,'USD',crossEur]);
    }
    return phone;
  };
  const hybridFixture=async()=>{
    const fixtureUser=uuid();
    await admin.query('insert into auth.users values ($1)',[fixtureUser]);
    const fixtureOwner=await connect(fixtureUser);
    const {household_id:h}=await rpc(fixtureOwner,'mora_create_household',['Processor regression',crossSnapshot]);
    for(const client of [owner,member]) {
      await rpc(client,'mora_join_household',[await rpc(fixtureOwner,'mora_create_invitation',[h])]);
    }
    return {h,phone:await hybridPhone(h)};
  };
  const hybridLedger=async(h)=>(await rpc(owner,'mora_get_household',[h])).snapshot;
  const hybridConflictOf=async(h,id)=>(await rpc(owner,'mora_list_pending',[h]))
    .find(c=>c.potential_duplicate?.candidates.some(o=>o.id===id))?.potential_duplicate;
  const hybridSend=(phone,source,name,amount='6.23',currency='USD',at=hybridAt)=>
    rpc(anon,'mora_capture_payment_from_source',[phone.token,uuid(),amount,currency,name,at,
      source==='wallet_transaction'?'Card descriptor':source==='bank_sms'?'SMS':'Issuer notification',source]);
  const hybridTx=(capture,name)=>({id:capture.id,date:hybridAt,merchant:name,amount:-5.82,accountID:crossEur,kind:'expense',note:'',tags:[],
    conversion:{originalAmount:-6.23,originalCurrency:'USD',accountCurrency:'EUR',rate:0.9248973365,bankFeePercent:1,date:hybridAt,provider:'Visa'}});
  await check('processor descriptors collapse pending captures in both arrival orders and preserve stale reviews',async()=>{
    for(const reverse of [false,true]) {
      const {h,phone}=await hybridFixture();
      const first=await hybridSend(phone,reverse?'wallet_notification':'wallet_transaction',reverse?hybridDisplay:hybridName);
      const second=await hybridSend(phone,reverse?'wallet_transaction':'wallet_notification',reverse?hybridName:hybridDisplay);
      assert.equal(second.state,'duplicate');
      const before=(await hybridLedger(h)).transactions.length;
      await rpc(owner,'mora_review_capture',[h,first.id,hybridTx(first,reverse?hybridDisplay:hybridName)]);
      await rpc(member,'mora_review_capture',[h,second.id,hybridTx(second,'Stale review')]);
      assert.equal((await hybridLedger(h)).transactions.length,before+1);
      assert((await rpc(owner,'mora_list_capture_duplicates',[h])).some(c=>c.id===second.id && c.transaction_id===first.id));
    }
  });
  await check('processor descriptors match booked conversions in both orders including the SMS third source',async()=>{
    for(const reverse of [false,true]) {
      const {h,phone}=await hybridFixture();
      const first=await hybridSend(phone,reverse?'wallet_notification':'wallet_transaction',reverse?hybridDisplay:hybridName);
      await rpc(owner,'mora_review_capture',[h,first.id,hybridTx(first,reverse?hybridDisplay:hybridName)]);
      const before=(await hybridLedger(h)).transactions.length;
      assert.equal((await hybridSend(phone,'bank_sms','SPO*HYBRIDCOFFEE-THEHEIGHJERSEY CITY')).state,'duplicate');
      const second=await hybridSend(phone,reverse?'wallet_transaction':'wallet_notification',reverse?hybridName:hybridDisplay);
      assert.equal(second.state,'duplicate');
      assert.equal((await hybridLedger(h)).transactions.length,before);
      // Same channel, amount/currency/time mismatches and another phone stay independent.
      assert.equal((await hybridSend(phone,reverse?'wallet_transaction':'wallet_notification',reverse?hybridName:hybridDisplay)).state,'pending');
      assert.equal((await hybridSend(phone,'wallet_notification',hybridDisplay,'6.24')).state,'pending');
      assert.equal((await hybridSend(phone,'wallet_notification',hybridDisplay,'6.23','EUR')).state,'pending');
      assert.equal((await hybridSend(phone,'wallet_notification',hybridDisplay,'6.23','USD','2026-12-10T21:00:00Z')).state,'pending');
      const other=await hybridPhone(h);
      assert.equal((await hybridSend(other,'bank_notification',hybridDisplay)).state,'pending');
    }
  });
  await check('normalized processors still require cross-account review',async()=>{
    const {h,phone}=await hybridFixture();
    await rpc(owner,'mora_set_wallet_route',[h,null,phone.id,'Issuer notification','USD',crossUsd]);
    const first=await hybridSend(phone,'wallet_transaction',hybridName);
    const second=await hybridSend(phone,'wallet_notification',hybridDisplay);
    assert.equal(second.state,'pending');
    assert(await hybridConflictOf(h,first.id));
    assert(await hybridConflictOf(h,second.id));
  });

  await check('normalized processors do not choose between two booked purchases',async()=>{
    const {h,phone}=await hybridFixture();
    for(let i=0;i<2;i++) {
      const capture=await hybridSend(phone,'wallet_transaction',hybridName);
      assert.equal(capture.state,'pending');
      await rpc(owner,'mora_review_capture',[h,capture.id,hybridTx(capture,hybridName)]);
    }
    assert.equal((await hybridSend(phone,'wallet_notification',hybridDisplay)).state,'pending');
    assert.equal((await hybridLedger(h)).transactions.length,2);
  });

  await check('same-minute purchase details with unrelated names use shared review before any automatic booking',async()=>{
    for(const reverse of [false,true]) for(const booked of [false,true]) for(const keepAll of [false,true]) {
      const {h,phone}=await hybridFixture();
      const first=await hybridSend(phone,reverse?'wallet_notification':'wallet_transaction','Harbor Restaurant');
      if(booked) await rpc(owner,'mora_review_capture',[h,first.id,hybridTx(first,'Harbor Restaurant')]);
      const before=await hybridLedger(h);
      const second=await hybridSend(phone,reverse?'wallet_transaction':'wallet_notification','Card Terminal 042','6.23','USD','2026-12-10T20:46:59Z');
      assert.equal(second.state,'pending');
      const question=await hybridConflictOf(h,second.id);
      assert(question); assert.equal(question.candidates.length,2);
      assert.equal(await hybridConflictOf(h,first.id).then(g=>g.id),question.id);
      assert.deepEqual(await hybridLedger(h),before,'detection must not book or remove a purchase');
      await assert.rejects(()=>rpc(owner,'mora_review_capture',[h,second.id,hybridTx(second,'Card Terminal 042')]));
      await assert.rejects(()=>rpc(member,'mora_dismiss_capture',[h,second.id]));
      await denied(()=>rpc(anon,'mora_resolve_capture_conflict',[h,question.id,question.revision,second.id,false,'[]']));
      const txs=keepAll
        ? [...(booked?[]:[hybridTx(first,'Harbor Restaurant')]),hybridTx(second,'Card Terminal 042')]
        : [hybridTx(second,'Card Terminal 042')];
      await rpc(member,'mora_resolve_capture_conflict',[h,question.id,question.revision,keepAll?null:second.id,keepAll,JSON.stringify(txs)]);
      const after=await hybridLedger(h);
      assert.equal(after.transactions.length,keepAll?2:1);
      assert(after.transactions.some(tx=>tx.id.toLowerCase()===second.id && tx.merchant==='Card Terminal 042'));
      await rpc(owner,'mora_resolve_capture_conflict',[h,question.id,question.revision,first.id,false,'[]']);
      assert.deepEqual(await hybridLedger(h),after,'a stale second decision cannot overwrite the committed choice');
      await admin.query('update public.mora_captures set merchant=merchant where id=any($1::uuid[])',[[first.id,second.id]]);
      assert.equal(await hybridConflictOf(h,first.id),undefined,'a resolved review cannot reopen');
    }
  });
  await check('same-account name disagreement still requires every strong detail and different automation sources',async()=>{
    for(const mismatch of ['amount','currency','minute','phone','source','account']) {
      const {h,phone}=await hybridFixture();
      const first=await hybridSend(phone,'wallet_transaction','Harbor Restaurant');
      const other=mismatch==='phone'?await hybridPhone(h):phone;
      if(mismatch==='account') await rpc(owner,'mora_set_wallet_route',[h,null,phone.id,'Issuer notification','USD',crossUsd]);
      const second=await hybridSend(other,mismatch==='source'?'wallet_transaction':'wallet_notification','Card Terminal 042',
        mismatch==='amount'?'6.24':'6.23',mismatch==='currency'?'EUR':'USD',mismatch==='minute'?'2026-12-10T20:47:00Z':hybridAt);
      assert.notEqual(second.state,'duplicate',mismatch);
      assert.equal(await hybridConflictOf(h,first.id),undefined,mismatch);
      assert.equal(await hybridConflictOf(h,second.id),undefined,mismatch);
      assert.equal((await hybridLedger(h)).transactions.length,second.state==='recorded'?1:0,mismatch);
    }
  });

  const memoryPair=async(keepAll)=>{
    const {h,phone}=await hybridFixture();
    const first=await hybridSend(phone,'wallet_notification','City Rail');
    const second=await hybridSend(phone,'bank_notification','XYZ BUS TICKET');
    const g=await hybridConflictOf(h,first.id);
    const txs=[hybridTx(second,'XYZ BUS TICKET')];
    if(keepAll) txs.push(hybridTx(first,'City Rail'));
    await rpc(owner,'mora_resolve_capture_conflict',[h,g.id,g.revision,keepAll?null:second.id,keepAll,JSON.stringify(txs)]);
    return {h,phone};
  };
  const historicalPair=await memoryPair(false);
  const historicalLedger=await hybridLedger(historicalPair.h);
  await admin.query(await fs.readFile(path.join(here,'../supabase/migrations/20261221080000_wallet_review_memory.sql'),'utf8'));
  assert.deepEqual(await hybridLedger(historicalPair.h),historicalLedger);
  const future='2026-12-12T12:02:00Z';
  await check('past and new keep-one decisions match both arrival orders, pending and converted expenses',async()=>{
    for(const booked of [true,false]) for(const reverse of [true,false]) {
      const {h,phone}=booked && reverse ? historicalPair : await memoryPair(false);
      const wallet=()=>hybridSend(phone,'wallet_notification','City Rail','6.23','USD',future);
      const push=()=>hybridSend(phone,'bank_notification','XYZ BUS TICKET','6.23','USD',future);
      const first=await (reverse?push():wallet());
      const tx={...hybridTx(first,reverse?'XYZ BUS TICKET':'City Rail'),date:future};
      if(booked) await rpc(owner,'mora_review_capture',[h,first.id,tx]);
      const second=await (reverse?wallet():push());
      assert.equal(second.state,'duplicate');
      if(!booked) await rpc(owner,'mora_review_capture',[h,first.id,tx]);
      assert.equal((await hybridLedger(h)).transactions.length,2);
      assert((await rpc(owner,'mora_list_capture_duplicates',[h])).some(c=>c.id===second.id && c.transaction_id===first.id));
      assert.notEqual((await (reverse?wallet():push())).state,'duplicate','one duplicate per channel');
    }
  });
  await check('memory never crosses phone, route, source, minute or ambiguity; keep-all stays separate',async()=>{
    for(const mismatch of ['phone','account','source','minute','ambiguous','keepAll','amount','label','merchant','none']) {
      const {h,phone}=await memoryPair(mismatch==='keepAll');
      const device=mismatch==='phone'?await hybridPhone(h):phone;
      if(mismatch==='account') await rpc(owner,'mora_set_wallet_route',[h,null,device.id,'Issuer notification','USD',crossUsd]);
      const first=()=>hybridSend(device,'wallet_notification','City Rail','9.80','USD',future);
      const a=await first();
      if(mismatch==='ambiguous') await first();
      const b=await rpc(anon,'mora_capture_payment_from_source',[device.token,uuid(),mismatch==='amount'?'9.81':'9.8','USD',
        mismatch==='merchant'?'XYZ OTHER':'XYZ BUS TICKET',mismatch==='minute'?'2026-12-12T12:03:00Z':future,
        mismatch==='label'?'SMS':'Issuer notification',mismatch==='source'?'bank_sms':'bank_notification']);
      assert.equal(b.state==='duplicate',mismatch==='none',mismatch);
      if(['phone','keepAll','ambiguous','merchant','source','label'].includes(mismatch)) assert(await hybridConflictOf(h,a.id),mismatch);
    }
  });
  await check('dismiss and remember is atomic, stale-safe, member-only and scoped to the confirmed currency',async()=>{
    const {h,phone}=await hybridFixture();
    const send=(currency,merchant)=>rpc(anon,'mora_capture_payment_from_source',[phone.token,uuid(),'8.45',currency,merchant,future,'New SMS','bank_sms']);
    const c=await send('USD','Market');
    const card=(await rpc(owner,'mora_list_wallet_cards',[h])).find(w=>w.card==='New SMS');
    const args=[h,c.id,card.id,'USD',crossUsd];
    const act=(values,client=owner)=>rpc(client,'mora_dismiss_and_link_card',values);
    await denied(()=>act(args,anon));
    await denied(()=>act(args,outsider));
    await denied(()=>rpc(owner,'mora_remembered_pair',[null,null]));
    await assert.rejects(()=>act([crossH,...args.slice(1)]));
    await assert.rejects(()=>act([h,c.id,card.id,'EUR',crossUsd]));
    await assert.rejects(()=>act([...args.slice(0,4),uuid()]));
    assert((await rpc(owner,'mora_list_pending',[h])).some(o=>o.id===c.id && !o.card_linked));
    assert(await act(args,member));
    assert(await act(args),'lost response');
    await assert.rejects(()=>act([...args.slice(0,4),crossEur]));
    assert.equal((await hybridLedger(h)).transactions.length,0);
    assert.equal((await send('USD','Other Market')).state,'recorded');
    assert.equal((await send('EUR','Other Market')).card_linked,false);
    assert.equal((await hybridLedger(h)).transactions.length,1);
  });

  await check('a racing account choice cannot redirect the card or book the dismissed item',async()=>{
    const {h,phone}=await hybridFixture();
    const c=await rpc(anon,'mora_capture_payment_from_source',[phone.token,uuid(),'2.15','USD','Race',future,'Unlinked','bank_sms']);
    const card=(await rpc(owner,'mora_list_wallet_cards',[h])).find(w=>w.card==='Unlinked');
    const act=(client,account)=>rpc(client,'mora_dismiss_and_link_card',[h,c.id,card.id,'USD',account]);
    const results=await Promise.allSettled([act(owner,crossEur),act(member,crossUsd)]);
    assert.equal(results.filter(r=>r.status==='fulfilled').length,1);
    const updated=(await rpc(owner,'mora_list_wallet_cards',[h])).find(w=>w.id===card.id);
    assert.equal(updated.routes[0].account_id,(results[0].status==='fulfilled'?crossEur:crossUsd).toLowerCase());
    assert.equal((await hybridLedger(h)).transactions.length,0);
  });

  assert(saved.includes('-123456789012.123456'));
  await fs.mkdir(path.join(here,'fixtures'),{recursive:true});
  await fs.writeFile(path.join(here,'fixtures/backend-ledger.json'),saved+'\n');
  console.log(`${checks} PostgreSQL integration checks passed. Backend snapshot exported for Swift compatibility tests.`);
} finally {
  await Promise.allSettled(clients.map(client=>client.end()));
  if(server && server.exitCode===null) { const exited=once(server,'exit'); server.kill('SIGTERM'); await exited; }
  await fs.rm(runtime,{recursive:true,force:true});
}
