# Filestash Admin Access and Route

Back to: [Filestash Deploy Guide](../../filestash-deploy.md)

## Table of Contents

- [Rules](#rules)
- [Gateway Clusters](#gateway-clusters)
- [Ingress Clusters](#ingress-clusters)
- [DNS Sequence](#dns-sequence)
- [just filestash admin](#just-filestash-admin)
- [SMTP](#smtp)
- [just filestash probe-admin](#just-filestash-probe-admin)

## Rules

- Set `ADMIN_PASSWORD` before the route exists, so no visitor can do the first-run setup.
- A password alone is not enough. The internet must not reach `/admin` or `/admin/api/*`.
- Staff use the admin console only through `just filestash admin`.
- The port-forward serves only `/admin`. Filestash compares the request host with `applicationURL` and rejects other hosts on every other path. User logins, links, and share pages work only at `https://<filestash-host>/`.
- If `probe-admin` fails, turn the route off and report the variant.
- The browser shell `/admin/tty/` stays off (`features.server.console_enable=false`). `verify` checks it.

## Gateway Clusters

The `filestash` route in `gateway/Pulumi.<stack>.yaml` has `blockedPathPrefixes: [/admin]`. Each blocked prefix gets a rule with a `RequestRedirect` to `/` (HTTP 302) and no backend. Gateway API selects the longest prefix, so `/admin` and every path under it never reach Filestash. The route is `enabled: false` until [Turn On the Public Route](../../filestash-deploy.md#8-turn-on-the-public-route).

| Key | Value |
|---|---|
| `routes.filestash.hosts` | `<filestash-host>` in Git. Set `routes.filestash.hosts.0` to the real host at the route step. With the route on, a placeholder stops `just gateway deploy`. |
| `routes.filestash.tlsSecret` | `filestash-tls` |
| `routes.filestash.serviceName` / `servicePort` | `filestash` / `8334` |
| `routes.filestash.blockedPathPrefixes` | `/admin` (each value must start with `/`) |

## Ingress Clusters

Set `ingress.hosts.0` and `ingress.enabled` in the `filestash` stack at the route step. The stack then makes Ingress `filestash-admin-block` on `Prefix /admin` with `nginx.ingress.kubernetes.io/permanent-redirect: /`. Ingress `filestash` sets `proxy-body-size: 0`, `proxy-request-buffering: off`, and 3600-second read and send timeouts. A 60-second proxy timeout breaks large uploads.

## DNS Sequence

1. Deploy with the route off. Set up the state backup.
2. Set the route to ON for the cluster:
   - Gateway clusters: set `routes.filestash.hosts.0` and `routes.filestash.enabled` in the `gateway` stack, then run `just gateway deploy`.
   - Ingress clusters: set `ingress.hosts.0` and `ingress.enabled` in the `filestash` stack, then run `just filestash deploy`.
3. Commit the stack file that changed.
4. Add the DNS `A` record. The certificate issuer makes the TLS Secret after the record resolves.
5. From a host outside the cluster, run `just filestash probe-admin --host <filestash-host>`.
6. Make the links and publish a test file. Then, from the same host, run `just filestash probe-public --host <minio-host> --key <dataset>/<file>`. Refer to [just filestash probe-public](operations.md#just-filestash-probe-public).
7. Do the [isolation tests](first-run.md#isolation-tests) at `https://<filestash-host>/`. Then do the [restore test](backup-restore.md#test-restore).

If a probe or an isolation test fails, set the `enabled` key back to `false` and deploy again.

## just filestash admin

### What It Does

Opens a port-forward to Service `filestash` for the admin console. The recipe makes no change.

### Behavior

1. Reads the namespace from the stack file. A `--namespace` that differs from the stack file stops the recipe.
2. Stops when `--port` is not a number.
3. Forwards local port `--port` to port 8334 of Service `filestash`.
4. Prints `http://localhost:<port>/admin` (admin console) and the public file manager URL.
5. Keeps the port-forward open until you press Ctrl-C. The port-forward stops when the recipe exits.

Use a different `--port` when port 8334 is not free on the operator host.

### Flags

| Flag | Required | Default | Notes |
|---|---|---|---|
| `--port` | No | `8334` | The local port. Digits only. |
| `--stack` | No | `$PULUMI_STACK` | |
| `--namespace` | No | `properties.namespace` | A value that differs from the stack file stops the recipe. |

## SMTP

An upload link with an email list sends a six-character code by email. Without SMTP, the link fails with `Couldn't send email`. Open `http://localhost:8334/admin` through `just filestash admin` and set the `email` fields (server, port `587`, username, password, and from). For Mailgun, use an SMTP credential password, not the API key. Filestash encrypts the password in `config.json` with `CONFIG_SECRET`. Do not put SMTP values in Git.

## just filestash probe-admin

### What It Does

Checks from outside the cluster that no admin path variant reaches the admin console or the admin API. The recipe makes no change.

### Behavior

1. Sends `GET`, `POST`, `PUT`, `DELETE`, and `OPTIONS` with `curl --path-as-is` to each path in the table. `--path-as-is` sends each variant unchanged.
2. Compares each response with the pass rule of its row.
3. Fails closed. Each failed request prints `FAIL`, and the recipe exits non-zero at the end.

| Paths | Pass |
|---|---|
| `/admin`, `/admin/`, `/admin/api/session`, `/admin/api/config`, `/admin/api/logs`, `/admin/tty/` | A 3xx redirect to `https://<host>/` (the block rule). |
| `/Admin`, `//admin`, `/./admin`, `/x/../admin` | No admin content. |
| `/%61dmin`, `/%61dmin/api/session`, `/admin%2Fapi/config`, `/admin%2Fapi/session` | A 3xx or 4xx, and no admin content. |

Every path fails on no response, on the admin page marker `backoffice`, or on any JSON body with `"status"` (any status code). One exception passes: a 404 with the Filestash error `{"status":"error","message":"Not Found"}`. Filestash sends that error for an unknown route, for example `/Admin`, so it is not admin content.

### Flags

| Flag | Required | Default | Notes |
|---|---|---|---|
| `--host` | Yes | none | The public Filestash host, not the MinIO host. |

The recipe takes no `--stack` or `--namespace`. It uses the public URL only.
