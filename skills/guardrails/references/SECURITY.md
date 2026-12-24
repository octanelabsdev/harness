<!-- guardrails v1 | SECURITY playbook -->
You are here because you are about to write or change code that: takes input from a user, a request, a file, or another system; decides who may see or change something; builds a query, a shell command, a file path, a URL, or HTML; handles a secret, a token, a password, or personal data; signs a user in or out or changes how an account is protected; or adds a dependency.

Agent-written code misses security issues in a predictable way: it makes the feature work for the person in front of it and never asks what a different person, or a hostile one, could do with the same endpoint. Tests pass because tests use honest input. These items are the questions an attacker asks first.

Echo protocol: for each item that applies, write one line — `SEC<n>: PASS — <evidence: file:line>` | `SEC<n>: FAIL — <the hole>` | `SEC<n>: N/A — <why it can't apply>`. A FAIL is fixed in this change. It is never an improvement for later. But the engineer decides what the product does: when a fix adds something the user sees or must do that the request did not ask for (a password prompt, an extra step, a lockout), recommend it and ask the engineer before building it. Do not build it and report it afterwards.

- SEC1. Authorization on every record. Every read, update, and delete loads the record through the current user's scope (`current_user.posts.find(id)`, a policy check, a tenant filter), never by id alone. Ask: if I change the id in the URL, do I see someone else's data? Add a test where a second user tries it and gets refused.
- SEC2. No input in a query, command, or path as text. Use bound parameters or the ORM's hash conditions, never string-built SQL. Pass shell arguments as an array, never through a shell string. Resolve file paths and check they stay inside the folder they belong to (`..`, absolute paths, symlinks).
- SEC3. Escape output for where it goes. Use the framework's escaping for HTML. Every `raw`, `html_safe`, `dangerouslySetInnerHTML`, `|safe`, or `v-html` needs a line saying why that value can't hold user input.
- SEC4. Accept only the fields you mean to. Use an allowlist of fields that may be assigned (strong params, a schema, a DTO). Role, owner, price, and verified flags are never assignable from a request.
- SEC5. Keep the framework's protections on. CSRF protection, secure cookie flags, the content security policy, and TLS checks stay on. Turning one off for a route needs a stated reason, such as a signed webhook.
- SEC6. Outbound requests and redirects. A URL that comes from input is checked against an allowlist of hosts before the server fetches it (SSRF) or redirects to it (open redirect).
- SEC7. Never deserialize untrusted data into objects. No `Marshal.load`, `pickle`, `YAML.load` (use `safe_load`), or `eval` on input.
- SEC8. Secrets stay out of code, logs, and errors. Read them from the environment or the credential store. Filter passwords, tokens, and personal data from logs and error reports. A secret that was committed is rotated, not just deleted.
- SEC9. Use the platform's crypto. Use secure random (`SecureRandom`, `secrets`, `crypto.randomBytes`) for tokens, a slow hash (bcrypt, argon2) for passwords, and a constant-time compare for tokens. Never write your own.
- SEC10. A new dependency is maintained and has no known vulnerability. Name its last release and run the stack's audit (`bundle audit`, `npm audit`, `pip-audit`, `govulncheck`) when one is available.
- SEC11. Sign-in, sign-out, and account security. Nothing from one user's visit is left for the next user on the same browser. Sign-in and sign-out reset the whole session (Rails: `reset_session`; the Rails 8 authentication generator does not do this). Keep pending per-user state, such as a 2FA setup key or a reset token, in the database under that user, not in the session or a cookie. A security change (2FA on or off, email, password, recovery codes) should ask for the current password; where the request does not say so, recommend it and ask the engineer first. Rate-limit every check of a password, code, or token. Add a test where user A starts the flow, signs out, user B signs in on the same browser, and B sees nothing of A's.

--- reference ---

## Why a FAIL is never deferred
The review rules let improvement findings wait for a later change. A security hole is not an improvement: it is open from the moment the code ships, and the person who finds it may not report it. The blind reviewer marks any exploitable finding `critical`, which keeps the commit blocked until it is fixed.

## Simple is safer
The secure version is almost always the plain framework call: the scoped finder, the bound parameter, the default escaping. Custom sanitizers, hand-built SQL, and home-made token schemes are where the holes are. When the secure way and the simple way look different, look again.
