# Filestash Sharing and File Management

Use this guide after cluster setup is complete. For cluster setup, deployment, backup, and upgrades, refer to [Filestash File Manager Deploy](filestash-deploy.md).

![Filestash Sharing Workflow](reference/filestash/filestash-sharing-workflow.png)

## Table of Contents

- [How Sharing Works](#how-sharing-works)
- [Staff Roles and Login Keys](#staff-roles-and-login-keys)
- [Log In to the File Manager](#log-in-to-the-file-manager)
- [Create the Public Link](#create-the-public-link)
- [Create an Upload Link for a Collaborator](#create-an-upload-link-for-a-collaborator)
- [What a Collaborator Sees](#what-a-collaborator-sees)
- [Review Uploads](#review-uploads)
- [Publish and Remove Files](#publish-and-remove-files)
- [Revoke and Audit Links](#revoke-and-audit-links)
- [Clean Up Old Uploads](#clean-up-old-uploads)
- [Related Documents](#related-documents)

---

## How Sharing Works

Filestash separates private collaborator uploads from public downloads across two folders:

- `/uploads/` holds files that collaborators send in. The internet cannot browse or download from `/uploads/`.
- `/downloads/` holds reviewed files for the public. Visitors browse `/downloads/` through one public link and download files from direct URLs.

A share URL (`https://<filestash-host>/s/<id>`) is only an identifier. On the server, Filestash ties that link to one folder, the allowed actions (read or upload), and the staff role that made the link. Because each link inherits the limits of the role that made it, staff use a different login role for each task.

---

## Staff Roles and Login Keys

You do not need to memorize staff login keys. Every `just` command on this page runs inside the cluster shell (`just cluster-env --env <env> --cluster <cluster>`). Print the keys for any role at any time:

```bash
just filestash login-keys --role intake
just filestash login-keys --role public
just filestash login-keys --role operator
```

Collaborators and public visitors never use these keys. They open only `/s/<id>` share links.

| Role | When you log in with it | What you do | What recipients get |
|---|---|---|---|
| `filestash-public` | Once during initial setup | Share `/downloads/` with **Read** only and no expiry. | One permanent public link where anyone can browse and download published files. |
| `filestash-intake` | Once per collaborator | Create `/uploads/<collaborator>/` and share it with **Upload** only, their email, and an expiry date. | A private upload link. The collaborator verifies their email with a six-character code and drops files into that folder only. |
| `filestash-operator` | When you review uploads | Open `/uploads/` to inspect or delete collaborator files. **Never make a share link in this session.** | Staff only. No links. |

One password is not printable: the admin console password for `http://localhost:8334/admin`. Store it in your team password manager. If you lose it, run `just filestash create-secret` and then `just filestash deploy` to apply the new password.

---

## Log In to the File Manager

The login form requires two **Advanced** fields in addition to the Access Key and Secret Key. If you leave them empty, Filestash rejects the login with `Not Allowed`. Your browser stays logged in through a session cookie until you log out or the cookie expires.

> [!NOTE]
> **DEV — `experiments` (nginx Ingress)**
> - File manager URL: `https://files.dictybase.dev/`
> - Region: `us-east-1`
> - Endpoint: `http://minio.dev.svc.cluster.local:9000`
> - Direct download host: `storage.dictybase.dev`

> [!WARNING]
> **PROD — `dcr-kube1` (Gateway)**
> - File manager URL: `https://<prod-filestash-host>/`
> - Region: `us-east-1`
> - Endpoint: `http://minio.prod.svc.cluster.local:9000`
> - Direct download host: `storage.dictycr.org`

For another cluster, read `s3.region`, `s3.endpoint`, and `applicationURL` from `filestash/Pulumi.<stack>.yaml`.

To log in:

1. Print the keys for the role that you need with `just filestash login-keys --role <role>`.
2. Open the file manager URL in your browser.
3. Type the **Access Key ID** and **Secret Access Key**.
4. Select the **Advanced** checkbox.
5. Type the **Region** and **Endpoint** for your cluster from the callout above.
6. Leave the other advanced fields empty and click **Connect**.

---

## Create the Public Link

Do this procedure once per cluster. After you save the link, you do not need to log in as `filestash-public` again unless you recreate the link.

1. Log in as `filestash-public`.
2. Stay at the top level `/` where the `downloads` folder is visible.
3. Select only the `downloads` folder (click its icon or checkbox, or Cmd/Ctrl-click). Do not open the folder.
4. Click **Share** on the top toolbar.
5. Enable **Read** only. Leave the user list, password, and expiry date empty.
6. Copy the link (`https://<filestash-host>/s/<id>`) and publish it for visitors.
7. Log out.

---

## Create an Upload Link for a Collaborator

Do this procedure each time a collaborator needs to send files.

1. Log in as `filestash-intake`.
2. Open `/uploads/` and create a folder for the collaborator, for example `smith-lab`.
3. Select only that folder (click its icon or checkbox, or Cmd/Ctrl-click). Do not open the folder.
4. Click **Share** on the top toolbar.
5. Enable **Upload** only.
6. Type the collaborator email address in the user list and set an expiry date.
7. Copy the link (`https://<filestash-host>/s/<id>`) and send it with the [Invitation Text](#invitation-text).

---

## What a Collaborator Sees

A collaborator needs no account. They need only the upload link and the email address that staff added to the link.

### Steps for the Collaborator

1. Open the upload link (`https://<filestash-host>/s/<id>`).
2. Type the email address that staff added to the link.
3. Open the email with the subject `Your verification code` and copy the six-character code. The code expires after 10 minutes.
4. Type the code on the page.
5. Drop files on the page or select them with the upload button.

### What the Collaborator Cannot Do

- View, list, or download any file. This rule also applies to files that the collaborator uploaded.
- Open the link with a different email address.
- Use the link after its expiry date or after staff delete the link.
- Access the folder of another collaborator.

If a collaborator uploads two files with the same name, the second file can replace the first. Ask collaborators to use unique file names.

### Invitation Text

> You can send your files to the dictyBase project with this link:
> `<upload link>`
>
> 1. Open the link and enter the email address `<email>`.
> 2. Enter the six-character code from the email "Your verification code". The code expires after 10 minutes.
> 3. Select your files, or drop them on the page.
>
> The link expires on `<date>`. You cannot see files after you upload them.
> Use a unique name for each file. If you have a problem, reply to this email.

### Common Collaborator Reports

| Report | Cause | Staff action |
|---|---|---|
| No email arrives | SMTP is not set, or the email is in spam. | Check SMTP in the admin console. Refer to [SMTP](reference/filestash/admin-access.md#smtp). |
| `Couldn't send email` | SMTP failure. | Same as above. |
| The code does not work | The code expired after 10 minutes. | Ask the collaborator to request a new code. |
| Filestash refuses the email | The address is not on the link. | Add the address to the link, or make a new link. |
| The link does not open | The link expired or staff deleted it. | Make a new link. |

---

## Review Uploads

Collaborators cannot see files after upload. Staff inspect the files and confirm arrival.

1. Log in as `filestash-operator`.
2. Open `/uploads/<collaborator>/` and inspect the files.
3. Delete any unwanted files if necessary.
4. Reply to the collaborator with the list of files that arrived.

**Never make a share link in a `filestash-operator` session.** A link made in that session inherits read and delete permissions on `/uploads/`.

---

## Publish and Remove Files

Staff never copy files in the web browser. Use `just filestash publish` from the terminal to copy reviewed files from `/uploads/` into `/downloads/`.

### Publish Reviewed Uploads

```bash
just filestash publish --source <collaborator>/<path> --dataset <name>
```

- `--source` is the folder path inside `/uploads/`, for example `smith-lab` or `smith-lab/2026-batch`.
- `--dataset` is the target folder name inside `/downloads/`. Use lowercase letters, digits, `.`, `_`, and `-` only.
- The recipe refuses to overwrite a file that is already in `/downloads/`.
- Published files appear immediately in the public `/downloads/` link. The recipe also prints direct download URLs.

> [!NOTE]
> **DEV — `experiments` direct download URL**
> `https://storage.dictybase.dev/downloads/<dataset>/<file>`

> [!WARNING]
> **PROD — `dcr-kube1` direct download URL**
> `https://storage.dictycr.org/downloads/<dataset>/<file>`

### Remove a Published File

```bash
just filestash unpublish-file --key <dataset>/<file> --confirm yes
```

The direct download URL returns HTTP 404 after removal. For full flags and lock recovery (`release-lock`), refer to [Operations](reference/filestash/operations.md#just-filestash-publish).

---

## Revoke and Audit Links

To revoke a share link immediately:

1. Log in with the role that made the link (`filestash-intake` or `filestash-public`).
2. Select the shared folder and click **Share**.
3. Delete the link from the list. The next request on that URL fails.

Revocation cannot recall files that a person downloaded earlier.

Run the share audit periodically to verify that every upload link has an expiry date and no link has write permission:

```bash
just filestash audit-shares
```

---

## Clean Up Old Uploads

List uploaded files older than a retention period (dry run by default):

```bash
just filestash purge-uploads --older-than <days>
```

Pass `--confirm yes` to delete the listed files. Refer to [Operations](reference/filestash/operations.md#just-filestash-purge-uploads) for full flags.

---

## Related Documents

- [Filestash File Manager Deploy](filestash-deploy.md) — cluster setup, backups, routes, upgrades, and verification
- [Operations](reference/filestash/operations.md) — full flag tables and lock recovery for `publish`, `unpublish-file`, `audit-shares`, and `purge-uploads`
- [Admin access and route](reference/filestash/admin-access.md) — admin console port-forward and SMTP setup
- [Users and policies](reference/filestash/users-and-policies.md) — optional security and MinIO policy details behind each role
- [Troubleshooting](reference/filestash/troubleshooting.md) — common errors and fixes
