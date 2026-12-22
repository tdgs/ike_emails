# IkeEmails

## Local development

The invoice PDFs are stored in S3. Locally that is a SeaweedFS container
(S3 on `127.0.0.1:8333`, credentials in `dev/seaweedfs-s3.json`):

* Run `docker compose up -d` to start the local S3 server
* Run `mix setup` to install and setup dependencies; it also creates the bucket
  (`mix storage.setup` does only that)
* Start Phoenix endpoint with `mix phx.server` or inside IEx with `iex -S mix phx.server`

Now you can visit [`localhost:4000`](http://localhost:4000) from your browser. Log in
first: `mix setup` makes the user `dev@example.com` with the password
`dev-password-123` in development.

* `/` is the monthly reconciliation: the transactions of a month, each with its
  invoices. A transaction gets an invoice by uploading its PDF or attaching one
  that exists, or is marked "no invoice needed" with a reason (tax, dividends, ...).
* `/transactions` shows your entire bank history, newest first, 50 rows per
  page. Expand a row to see the bank details, manage invoices and exemptions,
  or open that month in Reconciliation. Search by description, reference,
  sender or additional information. Filter by booking date, direction,
  reconciliation status and unsigned amount. Choose **Filters & sort** on a phone.
  Totals and **Export CSV** cover every matching page. The CSV preserves the
  nine original bank fields in crawler order. Import text columns as text in a
  spreadsheet to preserve leading zeros and avoid interpreting formulas.
* `/invoices` lists every invoice, and uploads one before its payment is known.
* `/settings` is where you say who you are (the name and VAT number of your business)
  and set up Elorus (your organization and your API key, see below).

Everything belongs to a user: each user sees only their own transactions, invoices and
settings.

`mix test` needs no S3 server; `mix test --include s3` also tests the S3 adapter
against the local one.

The invoices for income are issued in [Elorus](https://www.elorus.com). To read them
through its [API](https://developer.elorus.com) (`IkeEmails.Elorus`), each user sets up
their own account on `/settings`: the id of their organization (which every invoice of
the API carries as its `organization`) and their API key (found under "User Profile" in
Elorus), and "Use the Elorus demo environment" to work on a demo organization only.
Without a key the integration is off for that user. There are no environment variables
for it: users can work on different organizations.

The API key is kept sealed (`IkeEmails.Settings.SealedToken`): encrypted with a key made
from both the server key `SETTINGS_ENCRYPTION_KEY` and the login password of the user,
so a copy of the database is useless without the server key, and the server key is not
enough without the password. The password is asked when the key is saved, and again the
first time Elorus is used. That unlocks the key, which then lives only in memory, in a
process of its own for the user (`IkeEmails.Elorus.Connection`), until it has not been
used for 15 minutes, the user logs out or the server restarts. It is never in the
database in the clear, the session, the page or the logs. Unlocking is for the user and
not for the session: someone with a stolen session can use Elorus during that time
without the password.

With it, the panel to add an invoice to a transaction that is money in has a
section "Invoices in Elorus": a button asks Elorus for the invoices of the month
shown, the ones for the amount of the transaction first, and "Attach" downloads
the PDF and stores it as an invoice of the transaction. You are the issuer of
such an invoice, so set the name of your business (and its VAT number) on `/settings` to
say who you are; the client of the Elorus invoice becomes its receiver. Elorus allows 60
requests a minute and 1000 a day per user.

In development and in the tests the server key is a fixed one, in `config/dev.exs` and
`config/test.exs`: it is no secret, so do not put a real API key in a database that
others can read.

After a PDF is uploaded, "Extract with AI" reads it with a language model and fills
in the form (`IkeEmails.InvoiceExtractor`); you review the values and save. It is
not tied to a vendor: set `AI_MODEL` to a provider and a model, such as
`anthropic:claude-sonnet-5-5` or `openai:gpt-5`, and the API key of that provider in
its own variable (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GOOGLE_API_KEY`, ...). The
work is done by [ReqLLM](https://hex.pm/packages/req_llm), which lists the providers
and the models. The model must accept PDFs. Switching provider is a change of
`AI_MODEL` and the key. The PDF is sent to the provider you choose, only when the
button is clicked. It is also told the business of the user, from `/settings`, to tell
the invoices they issued from those they received. Without `AI_MODEL` the feature is off.

With `AI_MODEL` set, the reconciliation of a month also has "Propose matches"
(`IkeEmails.MonthClose`): the model looks for the invoice of every transaction that is
still open, among the invoices you have stored and, for income, in Elorus, and leaves a
proposal on the ones it can settle: attach an invoice, import one from Elorus, or mark
the transaction as needing no invoice. Nothing changes until you approve a proposal, and
you can reject it. A new run replaces the proposals of the month; the ones to import from
Elorus stay while it is locked, and a run that fails leaves the old ones. A run goes on
when you leave the page and takes a minute or so, and a second run of the same month is
refused until it ends. It asks Elorus for at most three months. A proposal is dropped when
you settle its transaction yourself. Elorus is searched only
while it is unlocked, so unlock it first (in the panel of a transaction that is money in)
to have proposals for income. A run sends more to the provider than reading a PDF does:
the open transactions of the month (date, amount, description and the details of the
bank), the name and VAT number of your business, and of the invoices that may fit them
the names, numbers, dates and amounts, with the names of your clients in Elorus. No PDF
is sent.

In production the PDFs go to S3 or a compatible server, configured with the
environment variables `S3_BUCKET`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`
and `AWS_REGION` (and `AWS_ENDPOINT_URL_S3` for a server that is not AWS).

The settings on `/settings` are not shared: every user has their own business, Elorus
organization and API key. `AI_MODEL`, the API key of its provider and the rest of the
environment are for the whole server.

The errors are reported to [Sentry](https://sentry.io) when `SENTRY_DSN` is set (the DSN
is in the settings of the project, use an EU project for the data to stay in the EU).
Without it nothing is sent. What is reported is the exception, the request without its
body and cookies, and the id of the user, never an email or an IP address. The release
is the commit that Kamal deployed.

Every call to Elorus and to the language model is also traced (`IkeEmails.Tracing`).
A trace of Elorus holds the method, the template of the path (never an invoice id), the
status and the time. A trace of the model (`gen_ai.chat`, shown by Sentry under
Explore, Agents) holds the provider, the model, the tokens, why it stopped and the size
of the PDF. Neither holds a header, a body, the prompt, the PDF or what was read from
it. Sentry does not scrub traces, so a new attribute has to be safe to send.

For MCP, look for `POST /mcp` and `PUT /mcp/upload` in Sentry. A tool call has a
child span named `mcp.tools.call <name>` with the internal user id and whether it
was a write. Check `mcp.outcome` on the child: a rejected tool call can still
return HTTP 200. Timeouts, service failures and caught exceptions raise issues
tagged `component:mcp`; routine refusals and invalid input do not. MCP monitoring
omits arguments, results, PDF contents, credentials, client ids and exception text.

## Manual Alpha Bank sync

Under **Settings → Alpha Bank**, save the myAlpha Web business username, password
and Greek IBAN for one account. Enter your IkeEmails password to encrypt them.
Saving does not contact the bank. Use **Sync bank** in Settings, Reconciliation
or Transactions and enter your IkeEmails password again for each run. A bank login may end an
existing Alpha Bank session. If the bank requests another factor, the crawler
cannot complete that challenge. Check the bank before retrying a refused login.

The server reads the last 365 days and the latest issued statement, regardless
of the month or filters displayed. You can close the tab. All three pages show the current run
and the last result in UTC. One run per user is allowed. A server restart
interrupts it, and the next status check marks it interrupted. Sync again to
resume importing. The same transactions keep their invoice links and exemptions.
A different PDF for the same month replaces the old one. Keep using the same
account when replacing credentials, because the ledger and statements are per user.

A balance mismatch prevents imports. If the bank stops sending details, the sync
keeps verified rows and reports the incomplete result. A skipped transaction lacked
details, a rejected line had a bad date, and an invalid row failed validation.
A failed statement download or upload leaves imported transactions in place.

The username, password and IBAN share a sealed payload bound to the user and
the bank integration. They use the same server key and password derivation as
Elorus, with a separate salt and purpose. The worker opens them for one run only.
Removing the login keeps imported records. Backups can retain the sealed payload
for 30 days. Losing or changing `SETTINGS_ENCRYPTION_KEY` requires re-entering
both bank and Elorus credentials. **Never save real bank credentials in development
or tests**, which have fixed server keys. A future password change must reseal
both integrations. A password reset must clear both.

The server runs Chromium headlessly using a temporary, isolated profile. In local
development install Chrome or Chromium and set `CHROME_PATH` if needed. Run
`mix test --include chrome` to exercise a real browser against local test pages.
The standalone crawler and API continue to work.

## Users

There is no public sign-up page. Operators can create accounts with a password of
at least 12 characters. The command asks for the password without showing it, so that it
is not in the history of the shell:

    mix user.create me@example.com

In production, where there is no Mix, use the release, through Kamal (`-i` gives it the
terminal it asks the password on):

    kamal app exec -i 'bin/ike_emails eval "IkeEmails.Release.create_user(~s(me@example.com))"'

Existing and new accounts have the `user` role. To grant the first administrator
the additional `admin` role, run one of these commands for an existing account:

    mix run --no-start -e 'IkeEmails.Release.promote_admin("me@example.com")'
    kamal app exec 'bin/ike_emails eval "IkeEmails.Release.promote_admin(~s(me@example.com))"'

In **Admin → Create user**, enter an email and share the setup link privately.
No email is sent. Anyone with the link can set the first password. It works once
and expires in 24 hours. Entering the address again replaces an unused link.
Once setup is complete, admins can grant or revoke `admin` for other accounts
under **User roles**. This does not give access to another user's financial data.

Ten wrong passwords for a user within 15 minutes refuse every login of that user, the
right password too, until those 15 minutes are over (`IkeEmails.Accounts.LoginThrottle`).
A login is good for 14 days.

There is no password reset yet. Do not delete a user to start over: their transactions,
invoices and settings (the sealed Elorus key too) go with them.

The Elorus API key of a user is sealed with their password, so the day passwords can be
changed, a change must seal the key again (`IkeEmails.Settings.reseal_elorus_token/3`),
and a reset, where the old password is not known, must remove it
(`IkeEmails.Settings.clear_elorus_token/1`). The user then enters the key again.

## Deploying

The app runs on one server, deployed with [Kamal](https://kamal-deploy.org)
(`config/deploy.yml`). Every push to `main` runs the tests and, when they pass, the
GitHub Action `.github/workflows/deploy.yml` builds the image on the runner, pushes it to
`ghcr.io/tdgs/ike-emails` and rolls it out. Migrations run when the container starts, and
if one fails the previous version keeps running. To deploy without a push:

    gh workflow run deploy.yml --ref main

`make deploy` deploys from this machine instead, building the image on the server. To go
back to an older version, run `kamal rollback <version>` through
`op run --environment "$OP_ENVIRONMENT" --`.

Going back to a version without **Admin access** for assistants disconnects every
assistant that was given it. Within 15 minutes it loses all its access, the ledger too,
and its admin has to connect it again (see "Connect an assistant over MCP"). Other
connections keep working.

The server, the domain and the 1Password Environment are not in the repository. They come
from these environment variables:

| Variable | What it is | Where it is set |
| --- | --- | --- |
| `DEPLOY_HOST` | Address (IP or name) of the server, which `config/deploy.yml` deploys to over SSH as `deploy`, and where the db accessory runs | The 1Password Environment `ike-emails-prod`, and the secret `DEPLOY_HOST` of the `production` environment on GitHub |
| `APP_HOST` | Domain of the app, without `https://`: the host of kamal-proxy (and its TLS certificate), `PHX_HOST`, and the health check after a deploy | The 1Password Environment `ike-emails-prod`, and the secret `APP_HOST` of the `production` environment on GitHub |
| `OP_ENVIRONMENT` | ID of the 1Password Environment `ike-emails-prod`, for `op run --environment "$OP_ENVIRONMENT" --`, `make deploy` and `make sync-secrets` | Your shell, e.g. `export OP_ENVIRONMENT=<1password-environment-id>` |

`config/deploy.yml` reads `DEPLOY_HOST` and `APP_HOST` with `ENV.fetch`, so every `kamal`
command fails with a `KeyError` when one is missing: run Kamal through `op run`.
`deploy/backup/setup.sh` needs `DEPLOY_HOST` too. On GitHub they are secrets rather than
variables, so that they are masked in the logs of the Action.

The Action needs, once:

* a `production` environment on the repository (only the `main` branch may use it), with
  the secrets of `.kamal/secrets`, the secrets `DEPLOY_HOST` and `APP_HOST`, and the
  secret `DEPLOY_SSH_KEY`, which `make sync-secrets` copies from 1Password: all but the
  last from the Environment `ike-emails-prod`, `DEPLOY_SSH_KEY` from the SSH Key item
  "ike-emails GitHub Actions deploy key" in the Employee vault, whose public key is in
  `~/.ssh/authorized_keys` of `deploy` on the server. It also holds the
  variable `SSH_KNOWN_HOSTS` (the output of `ssh-keyscan -t ed25519 <server>` without the
  comment line, checked against the real host key);
* write access of this repository to the package `ike-emails` (the package settings,
  "Manage Actions access"), or the push to ghcr.io fails with a 403.

`SETTINGS_ENCRYPTION_KEY` is one of those secrets, and the container does not start
without it: it must be 32 random bytes in base64, which

    openssl rand -base64 32

makes. Put it in the Environment `ike-emails-prod` and run `make sync-secrets` before
merging, as a merge to `main` deploys. It seals the Elorus API keys that are in the
database, so keep it with the other secrets and do not derive it from `SECRET_KEY_BASE`,
which is changed to revoke the API tokens. If it is changed or lost nothing else is lost: the users
enter their Elorus API keys again on `/settings`, as the old ones cannot be opened. There
is no rotation without that, since it would take each user's password.

The keys that are unlocked are in the memory of the server only, so every deploy and
restart locks them: the first use of Elorus after one asks for the password again.
`config/deploy.yml` sets `ERL_CRASH_DUMP_BYTES=0`, as a crash dump of the VM would hold
the keys that are unlocked.

The database is backed up every night to R2, see `deploy/backup/backup.sh`. The backup
holds the sealed API keys, and a restore needs the age key of the backup, the
`SETTINGS_ENCRYPTION_KEY` of the app that made it, and the password of each user to open
them. Without the key the restored app works, but Elorus says that the key cannot be
unlocked and the user sets it again. Removing an API key on `/settings` deletes it from
the database but not from the backups, which are kept for 30 days: revoke it in Elorus
to be sure, as after any leak of the server key.

The Elorus and business settings used to be the environment variables `ELORUS_API_TOKEN`,
`ELORUS_ORGANIZATION_ID`, `ELORUS_DEMO`, `BUSINESS_NAME` and `BUSINESS_VAT`, which are not
read any more. After deploying, each user enters theirs on `/settings` and unlocks Elorus once.
Then delete the old secrets from the Environment and from GitHub, and revoke the old
Elorus API key and issue a new one, as it was in the GitHub secrets and the container
environment.

### Chromium in production

The release image installs Chromium and runs as an unprivileged user. The
`.kamal/hooks/pre-app-boot` hook installs a Docker seccomp profile on the host
before starting the web container. It uses the same SSH target as Kamal.
`deploy/chromium/profile.rb` starts with a pinned Moby default profile and
allows the namespace combinations needed by the Chromium sandbox. Keep that
profile up to date alongside Docker. The host must allow unprivileged user
namespaces. A browser startup failure should be investigated on the host with
the sandbox enabled.

For an authorized live check, run one sync, compare the transaction counts and
latest statement with the bank, then verify that another run adds no duplicates.
Keep the standalone crawler available until this check succeeds.

## Connect an assistant over MCP

The optional Streamable HTTP server is available to every existing IkeEmails user.
Each connection is bound to the account that approved it. Only connect a client
you trust with financial information. The assistant and its provider can receive
transaction descriptions, bank references, invoice fields and other results.

### Set up a client

Copy the HTTPS URL in **Settings → Connected assistants** (for example,
`https://example.org/mcp`).

**Claude Desktop** uses a hosted connector shared across your Claude account.
Requests pass through Anthropic’s cloud. No local bridge, client ID, secret or
API key is needed.

1. Open [Claude Connectors](https://claude.ai/customize/connectors) and choose
   **Add → Add custom connector**.
2. Paste the URL, choose **OAuth → Automatic registration (DCR)**, then
   **Add → Connect**.
3. Sign in to IkeEmails. Check that you started the request in Claude and the
   return address is `https://claude.ai/api/mcp/auth_callback`. This is the only
   hosted callback allowed. Start with **Read only** (the default) and choose
   **Connect**. Revoke the connection in **Settings → Connected assistants**.

**Codex and Claude Code** use native OAuth. Run the client and browser on the
same machine. Native callbacks must use `/callback` on localhost, 127.0.0.1
or ::1. Replace `example.org` in these commands with your server’s host.

For Codex, add the server and follow the sign-in prompt.

    codex mcp add ike --url https://example.org/mcp

For an explicit login requesting all levels, run the following command.
You can still choose a lower level in the browser.

    codex mcp login --scopes ledger:read,ledger:prepare,ledger:write,offline_access ike

For Claude Code, use the HTTP transport and sign in.

    claude mcp add --transport http ike https://example.org/mcp
    claude mcp login ike

Check the account and callback in the browser. The client supplies its own
display name. Approve only a connection you started. Read only is selected by
default. Each higher level includes the tools of the previous level. Admins
also see a separate **Admin access** choice, which is off by default.

| Permission | What it adds | Tools |
| --- | --- | --- |
| Read only (`ledger:read`) | Search transactions and invoices, reconcile totals, find candidates, check month progress, statement availability and stored bank sync status | `search_transactions`, `transaction_totals`, `get_transaction`, `search_invoices`, `get_invoice`, `find_matching_invoices`, `get_month_summary`, `list_proposals`, `list_statements`, `get_bank_sync_status` |
| Prepare for review (`ledger:prepare`) | Stage PDFs and suggest matches or exemptions for review in Invoices and the monthly reconciliation page | `prepare_invoice_upload`, `list_invoice_drafts`, `update_invoice_draft`, `propose_invoice_match`, `propose_no_invoice` |
| Direct editing (`ledger:write`) | Save invoices, edit fields, reconcile payments and decide proposals without another confirmation. Requires the account password on the IkeEmails consent page | `finalize_invoice_draft`, `update_invoice`, `attach_invoice`, `detach_invoice`, `mark_no_invoice`, `clear_no_invoice`, `approve_proposal`, `reject_proposal` |
| View users and invites (`admin:read`, admins only) | List every user’s email and roles, and the pending invitations | `list_users`, `list_pending_invitations` |
| Invite users (`admin:invite`, admins only) | Create one-use setup links, which the assistant and its provider can see. Requires the account password on the IkeEmails consent page | `create_invitation` |

The admin role is checked on every call: a user who loses it keeps the ledger
tools, and the admin tools return `forbidden`. To add admin access to an
existing connection, reconnect and choose it. Granting or revoking the admin
role is only possible in the browser.

A first request to try is “Show me the missing invoices for October 2026,
grouped by supplier. Suggest possible matches and leave uncertain ones open.”
The assistant cannot fetch PDFs, delete invoices, run a bank sync, change
credentials or import from Elorus. Approve Elorus imports in the browser.

Use **Settings → Connected assistants** to review changes or revoke a
connection immediately. Signing out of the website leaves the connection
active. Revoking stops future calls and unused uploads. Previously saved
edits, drafts and proposals stay in your account for review.

### Tool conventions

* Use ISO dates and `YYYY-MM` for months. Amounts are integer cents. Bank
  amounts are signed EUR, filter bounds are unsigned and inclusive. List
  pages start at 1 and contain up to 50 records. Totals cover all pages.
* Use the current `version` from the record when editing. Attaching or
  detaching also requires `invoice_version`. After `stale_version`, read the
  record again and reconsider the change. To propose a match, pass a candidate
  returned for this transaction and connection within the last 15 minutes.
* Supply a fresh `idempotency_key` for each change. Retrying an identical
  request on the same connection returns the original success receipt. Reusing
  a successful key for different arguments returns `key_reused`.
* To stage a PDF, call `prepare_invoice_upload` with `filename` and `fields`.
  A client with local file access must PUT the raw bytes to the returned
  `upload_url` with `Content-Type: application/pdf` and
  `Authorization: Bearer <upload_token>`. Keep the token out of URLs, logs
  and chat. It allows one successful upload of up to 20,000,000 bytes within
  ten minutes. Uploaded drafts expire after seven days. A saved invoice
  needs a PDF, issuer name, date, currency and positive amount. Staged files
  are cleaned up after finalization, discard or expiry.

### Enable the server

MCP is off by default. Run the normal migrations, set `PHX_HOST` to the
canonical HTTPS host without a scheme or trailing slash, and set
`MCP_ENABLED=true`. Generate a separate, persistent private signing key once
and store the resulting single line as the secret `MCP_SIGNING_KEY_BASE64`.

    openssl ecparam -genkey -name prime256v1 -noout | openssl base64 -A

For Kamal, `APP_HOST` supplies `PHX_HOST`. Add the key to the production
1Password Environment and run `make sync-secrets`. Set the GitHub production
environment variable `MCP_ENABLED` to `true` for the Action and set it in the
deployment environment for local Kamal deploys. The key is required only when
enabled. Unset the flag and redeploy to stop serving MCP. To permanently
disconnect a client, revoke its grant before disabling the server.

OAuth uses authorization code with S256 PKCE, dynamic client registration and
a resource audience of `https://<host>/mcp`. Access tokens last 15 minutes.
Assistants that register for `refresh_token` or receive `offline_access`
can renew access at the approved permission level. Otherwise the connection
ends after 15 minutes. The consent page shows which duration applies.
Refresh tokens rotate on use, expire after 30 days of inactivity and have
a 90-day absolute limit. Reuse invalidates the family.
The crawler token below is independent. A connection is limited to 120 tool
calls per minute on the application node.

For local tests, `mix test test/ike_emails_web/mcp_test.exs` uses a temporary
signing key, sandboxed PostgreSQL and in-memory PDF storage. For manual client
checks use a trusted HTTPS development host and synthetic records.

## API

The bank crawler logs in as a user, and pushes that user's bank transactions. It trades
the email and password for a token:

    POST /api/auth/token
    Content-Type: application/json

    {"email": "me@example.com", "password": "a long password"}

* `200` `{"data": {"token": "...", "token_type": "Bearer", "expires_in": 86400}}`
* `401` the email or the password is wrong, or missing.

The token is good for 24 hours (`expires_in`, in seconds), after which the crawler asks
for another. It is signed with the `SECRET_KEY_BASE`, so changing that revokes every
token.

It pushes the bank transactions with the token, one per request:

    POST /api/transactions
    Authorization: Bearer <token>
    Content-Type: application/json

    {"date": "2026-10-19", "value_date": "2026-10-17", "description": "ANTHROPIC* CLAUDE SU",
     "branch": "99", "transaction_id": "202610190993537650", "amount": "-90.00",
     "conversion_details": null, "sender_details": null, "additional_information": null}

The fields are the columns of the crawler's `transactions.csv`. `amount` is a
signed decimal string (negative is money out), dates are `YYYY-MM-DD`. The
last three fields are optional.

* `201` the transaction was stored.
* `200` the transaction was already stored; the stored one is returned. A
  transaction is told apart by `(transaction_id, amount, description)`, since
  the bank books a transfer and its fee under the same `transaction_id`. Pushing
  a statement again is therefore safe.
* `422` invalid fields: `{"errors": {"amount": ["is invalid"]}}`.
* `401` missing, wrong or expired token.

The transaction is stored for the user of the token. Two users can have the same
`(transaction_id, amount, description)`.

It also sends the PDF of the bank statement of each month, with the same token:

    PUT /api/statements/2026-10
    Authorization: Bearer <token>
    Content-Type: multipart/form-data

    file=@statement.pdf

The month in the path is `YYYY-MM`. A month has one statement, so sending it again is
safe:

* `201` the statement of the month was stored.
* `200` the month had a statement already. A different PDF replaced it, and the old
  one is deleted; the same PDF changed nothing. The stored statement is returned.
* `422` the month is not `YYYY-MM`, the `file` is missing, or it is not a PDF:
  `{"errors": {"month": ["is invalid"]}}`.
* `413` the PDF is too large. The request body is limited to 8 MB.
* `503` the PDF could not be stored, try again.
* `401` missing, wrong or expired token.

The response is `{"data": {"id", "month": "2026-10", "file_name", "file_size",
"file_sha256", "inserted_at", "updated_at"}}`.

## Learn more

* Official website: https://www.phoenixframework.org/
* Guides: https://hexdocs.pm/phoenix/overview.html
* Docs: https://hexdocs.pm/phoenix
* Forum: https://elixirforum.com/c/phoenix-forum
* Source: https://github.com/phoenixframework/phoenix
