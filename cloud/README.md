# Необязательная общая база и Apple Pay

Обычный учет Mora работает локально без регистрации. Общая база требует **собственного** проекта Supabase; разработчик не предоставляет общий сервер и не получает доступ к вашей базе. В публичной сборке нет заранее настроенного проекта, учетных записей или ключей.

## Подготовить проект

1. Создайте отдельный проект Supabase.
2. Выполните файлы из `supabase/migrations/` в SQL Editor по порядку имен. В существующем проекте выполняйте только новые миграции; повторная установка начальной схемы не требуется.
3. Создайте отдельного пользователя приложения для каждого участника в Authentication. Пароли вводят сами пользователи.
4. Для частной базы отключите открытую регистрацию. Скопируйте Project URL и Publishable key. `service_role` и Secret key в приложение вводить нельзя.

Адрес, ключи, учетные записи, приглашения и пользовательские данные никогда не добавляйте в Git, Issues или скриншоты.

## Подключить Mac

1. Начните собственный учет и создайте счет. Сохраните резервную копию JSON.
2. Откройте **Настройки → Общая база и Apple Pay → Настроить**.
3. Введите параметры своего проекта, email и пароль пользователя приложения.
4. На первом Mac создайте общую базу из локального учета.
5. Для другого Mac создайте код подключения и передайте его участнику лично. Войти нужно отдельным пользователем того же проекта. Перед заменой локальной базы приложение сохраняет резервную копию.

Открытая Mora проверяет изменения примерно каждые восемь секунд. Независимые изменения объединяются; конфликтующие требуют ручного выбора. Общие данные: счета, операции, категории, планы и история импортов. Настройки отображения и история отмены остаются локальными.

## Подключить iPhone к Mac

Как AirDrop: на iPhone откройте **Ещё → Общая база → Подключиться к Mac** и выберите Mac. Mac, подключенный к общей базе, покажет «iPhone хочет подключиться» и шестизначный код; тот же код виден на iPhone. Сверьте его и нажмите **Разрешить**. Mac передаст адрес проекта, Publishable key и одноразовое приглашение, iPhone войдет и откроет общую базу сам.

- В Supabase включите **Authentication → Sign In / Providers → Allow anonymous sign-ins**. iPhone станет отдельным участником без email и пароля. Если анонимный вход выключен, iPhone откроет форму входа с уже подставленными адресом, ключом и кодом.
- Приглашения создает владелец базы, поэтому разрешить подключение может только его Mac. Новое приглашение отменяет код, показанный ранее для другого участника.
- Устройства находят друг друга через Bonjour (`_mora-pair._tcp`) в одной сети Wi‑Fi или напрямую по peer‑to‑peer Wi‑Fi. Ключи X25519 одноразовые, iPhone заранее фиксирует свой ключ хешем, поэтому посредник не подберет совпадающий код. Ответ Mac зашифрован ChaChaPoly. Без нажатия «Разрешить» Mac ничего не передает. Запрос закрывается через 2 минуты.
- После удаления приложения анонимный участник теряется: подключите iPhone заново.

## Apple Pay / Wallet

Это экспериментальная интеграция через «Быстрые команды», **не банковская синхронизация**. Следуйте [инструкции для iPhone](shortcuts/IPHONE-SETUP.md). У каждого человека один ключ телефона с доступом только на отправку покупок. Автоматизация передаёт название карты; новая карта появляется в Mora после первой покупки, и её покупки ждут, пока участник не выберет для неё счёт. Покупки без названия карты идут в основной счёт ключа.

Если сумма, продавец или валюта неизвестны, покупка попадает во входящие для проверки. Пустые события Wallet без суммы, продавца и валюты пропускаются. Сумма бывает пустой, когда iOS запускает автоматизацию раньше, чем банк или транспортный оператор пришлёт её в Wallet. Тогда форма проверки предлагает сумму прошлой покупки у того же продавца. Сверяйте итог с выпиской. Прошлые покупки, возвраты, платежи физической картой и работа без интернета не гарантируются. Очередь повторной отправки в команде пока не реализована.

Сумма может приходить с символом валюты, например `$31.54`, или разделителями групп, например `1 234,56 €`. При пустом поле сервер определяет поддерживаемую валюту из форматированной суммы; явный код валюты имеет приоритет. `$` считается USD, `€` — EUR, `₽` — RUB. Открытая Mora автоматически обрабатывает полные покупки, включая старые входящие: получает тот же курс Visa, что форма обычной операции, применяет комиссию счета и округление в его валюте. Ручное подтверждение не требуется. При недоступности курса покупка остается во входящих до автоматической повторной попытки. Пока Mora закрыта или синхронизация выключена, сервер сохраняет такие покупки во входящие.

«Проверить» открывает ту же форму, что и новая операция: счет, сумма и название продавца предзаполняются. Источник Apple Wallet, метка телефона и время попадают в заметку. Категория предлагается по правилам, истории продавца и знакомым названиям; ее можно изменить вручную. Можно изменить валюту покупки, получить пересчет Visa, выбрать категорию, заметку и теги. Запись операции и обработка входящей покупки сохраняются в облаке вместе; повторная отправка не создает дубль. Если валюта неизвестна, выберите ее явно.

## Telegram-бот

Покупки можно записывать из Telegram через строгую форму (Mini App) или виджет в чате, без приложения Mora на телефоне. Бот работает как функция Supabase `mora-telegram` и пишет через отдельный ключ телефона. Установка описана в [инструкции](telegram/README.md).

## Импорт через AI-агента (удаленный MCP)

AI-агент (Claude, ChatGPT или другой клиент MCP) записывает операции прямо в общую базу. Mora забирает их при синхронизации. Каждая запись — один импорт: его видно и можно отменить в истории импортов.

1. Выполните миграцию `supabase/migrations/20261028090000_agent_import.sql` после `wallet_cards`.
2. Разверните функцию `supabase/functions/mora-mcp` с выключенной проверкой JWT. Через CLI: `supabase functions deploy mora-mcp --no-verify-jwt`. Или в панели Supabase: Edge Functions → Deploy a new function → Via Editor. Назовите функцию `mora-mcp`, вставьте `index.ts`, выключите «Verify JWT» и разверните.
3. В Mora на iPhone откройте «Ещё → Импорт через AI → Подключить AI-агента». Mora покажет адрес вида `https://<проект>.supabase.co/functions/v1/mora-mcp/<ключ>`.
4. Добавьте адрес как коннектор. Claude: на claude.ai «Настройки → Коннекторы → Добавить свой коннектор». ChatGPT: на chatgpt.com «Настройки → Приложения и коннекторы → Расширенные → Режим разработчика», затем создайте коннектор без авторизации. Коннектор появится и в мобильном приложении.
5. В чате приложите выписку или скриншот и попросите импортировать операции в Mora. Готовый запрос есть на том же экране.

У MCP два инструмента. `get_mora_context` возвращает названия счетов и категорий, базовую валюту и операции за 60 дней. `add_transactions` добавляет до 500 операций за раз. Сервер сначала проверяет все строки: при ошибке ничего не записывается, а агент получает список проблем. Уже записанные операции пропускаются: совпадают счет, день, сумма и описание или `external_id`. Без категории применяются правила Mora. Дата без времени сохраняется полднем UTC.

Адрес подключения работает как пароль: в базе хранится только его хеш, и Mora показывает его один раз. Функция не хранит секретов и вызывает базу с Publishable key. Ключ агента может только читать перечисленный контекст и добавлять новые операции. Изменять, удалять операции и счета он не может. Отключите агента в Mora, и адрес сразу перестанет работать. Выписки и контекст счетов попадают к выбранному AI-провайдеру.

## Хранение и ограничения

- Для комиссии покупок в валюте счёта установите миграцию `same_currency_purchase_fee` и обновите Mora на всех устройствах. После включения этой комиссии общий формат данных перейдёт на версию 5, которую старые приложения не смогут синхронизировать.
- Сессия приложения хранится в Связке ключей macOS. При обновлении локально подписанной сборки macOS может повторно запросить доступ.
- По сети данные передаются по HTTPS. Сквозного шифрования нет; администратор вашего Supabase-проекта имеет доступ к данным.
- Локальные JSON-файлы и резервные копии Mora не шифрует. Используйте защиту учетной записи macOS и диска.
- Максимальный облачный снимок — 4 МБ. Это интеграция для небольшой личной или семейной базы.
- Условия, лимиты и резервное копирование зависят от вашего тарифа Supabase. Проверяйте их перед использованием.

## Проверка на синтетических данных

`cloud/tests/integration.mjs` создает временный PostgreSQL без сетевого порта. Проверяет изоляцию участников, хеши ключей, повторы, входящие и точность сумм. Включенный пример `fixtures/backend-ledger.json` синтетический.

На Apple Silicon Mac с Node и pnpm:

```sh
cd cloud/tests
pnpm install --frozen-lockfile --ignore-scripts
pnpm test
```

Тесты не должны подключаться к настоящему проекту. Установка схемы и проверка SQL не гарантируют работу автоматизации Wallet на конкретном iPhone: проверьте ее отдельно небольшой реальной покупкой.

Справка: [ключи Supabase](https://supabase.com/docs/guides/api/api-keys), [Wallet automation](https://support.apple.com/guide/shortcuts/apd65c67538a/ios).

### Wallet import history

Apply `wallet_import_batches` after the Wallet review migration. `mora_collect_wallet_import` collects all recorded, unbatched Wallet purchases currently in the household into one import, regardless of purchase date or phone. Mora calls it after loading/booking the available purchases; subsequent loads create subsequent batches. It also picks up purchases from older Mora versions. Incomplete captures stay pending until reviewed. Collection takes the existing household lock, requires membership and is idempotent across retries and concurrent Macs. It never recreates removed purchases.

Batch records use the existing import-history format, with `source: Apple Shortcuts`; the existing batch preview and rollback apply. Swift histories remain computer-local.

### Wallet sender validation (30 October 2026)

Both generated senders require a nonblank amount and merchant before sending a request. The five-second diagnostic reads the same Wallet input immediately and after five seconds, chooses the later nonempty value for each field (falling back to the first), then applies the same check. If either field is still empty, it sends no request and reports that the purchase was not sent. Whitespace-only fields count as empty.

The delay does not fetch Wallet history or guarantee that the input object updates. A later independent Wallet invocation can deliver complete data, but this is not guaranteed; a purchase whose fields never arrive must be entered manually. Each invocation creates its own event ID once before the delay. That ID protects retries of that request, not separate automation invocations. Identical complete purchases are deliberately preserved.

Rebuild with `--wallet-delay-diagnostic --delay-seconds 5` for the delayed sender. Existing shortcuts on an iPhone must be replaced to receive this change. The schema and server capture endpoint are unchanged.

Use `--wallet-delay --delay-seconds 5` for the quiet delayed sender: it has the same field checks and no diagnostic notifications, including on skipped inputs. The diagnostic variant remains available explicitly. iOS automation banners and system error messages are separate from notifications generated by the shortcut.

Neither sender has an offline queue: after the delay it attempts one HTTP request. It does not save an unsent purchase locally or schedule a retry when connectivity returns. A network failure or lost server response does not tell you whether the server recorded the purchase; check Mora before manually recreating it. Reliable deferred delivery needs durable local storage, a separate retry trigger and reuse of the original event ID.

### Wallet review memory

Apply `wallet_review_memory` after `wallet_processor_merchant_identity`. New captures use the latest resolved two-item decision for the specific household, phone, account, currency, two card labels, sources and merchant names. Only a keep-one decision qualifies. Both labels must still point to the same active account and the new reports must have one matching original amount in the same minute. The migration leaves transactions and open questions alone.

In **Review**, select the account, then **Skip Purchase and Remember Account** to dismiss a duplicate and save the link together. This also routes other waiting purchases of that card label and currency. Ordinary dismissal saves no link.

For a Raiffeisen Serbia card SMS delayed by more than ten minutes and up to 24 hours, the iPhone compares its “Datum” field in Belgrade time with the local Wallet journal. A single delivered payment must match the amount and currency within ten minutes, the time within two minutes, and the merchant name (allowing a location suffix). Mora sends the matching Wallet time through the usual duplicate checks. The message text stays on the device.

### Wallet card routing

Since `card_currency_routes` (1 December 2026) a purchase is routed only by its card label and purchase currency (`mora_wallet_routes`). Each automation names a card its own way and a bank can debit each currency from a different account, so every (label, currency) pair is linked separately with `mora_set_wallet_route`, or by the first review of a purchase in that pair. A card has no main account and no accounts in other currencies any more; the paragraphs below describe the earlier model and remain for history.

The Mac now offers **Create iPhone shortcut** in Shared database and Apple Pay. Enter each Wallet card name and choose its account before saving the shortcut. The app calls `mora_create_wallet_setup` to create a phone token and its bindings atomically, then configures the bundled public `Resources/WalletSender.plist` template and signs the personal file locally with Apple's `shortcuts sign --mode people-who-know-me`. Failed signing can be retried without issuing another token. Regenerate the public template from `wallet_delay` in `cloud/shortcuts/build_shortcuts.py` when its actions change; keep its configuration public and its phone key all zeros.

Apply `wallet_card_currency_accounts` for multi-currency cards. A card keeps its main account (`account_id`) and may have accounts in other currencies (`mora_wallet_card_accounts`, at most one per currency, none in the main currency), set with `mora_set_wallet_card_accounts`. A purchase goes to the card account in the purchase currency, otherwise to the main account and is converted as before; waiting purchases are routed again when the accounts change. `mora_list_wallet_cards` adds `account_ids`. Wallet amounts and currencies with any three-letter code, e.g. `RSD 1,234.00`, are recognized.

Apply `wallet_shortcut_setup` and `wallet_missing_card_account` for this flow. These new keys require card identification. A missing card is held for explicit account selection, including on older clients (the pending capture has an unavailable account UUID); a new card is held until linked. Legacy keys retain their original fallback behavior. No historical transaction is moved by these migrations. The five-second sender now reads and passes `Card or Pass` on both reads, with the same later-value/first-value fallback as amount and merchant.

Apply `wallet_cards` after the currency inference migration and before installing a sender that passes `card`. `mora_capture_payment` gains an optional seventh argument `p_card`; the six-argument call is unchanged. Each new card is remembered per phone key and holds its purchases with the reason «Новая карта: выберите для неё счёт» until a member links it with `mora_link_wallet_card` (Mora does this from the review form or the Apple Pay cards list). Linking moves the card's waiting purchases to that account and recomputes their reasons; Mora then books complete ones as usual. `mora_list_pending` adds `card_id`, `card` and `card_linked`; `mora_list_wallet_cards` lists cards of active keys in the household.

The first reviewed purchase links an unassigned card and records the transaction under the same household lock and database transaction. A failed review leaves the card unlinked; a retry cannot replace an already committed purchase. Historical amount suggestions only use the known purchase currency when one was supplied.
