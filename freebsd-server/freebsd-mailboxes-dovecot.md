# Mailboxes with Dovecot on FreeBSD

An important part of self-hosting mail is setting up a proper IMAP server that can hold mail in a local mailbox for each authorized user, which you may have listed in an LDAP directory. This guide covers a way to set this up with [Dovecot](https://www.dovecot.org), which is a popular open-source option for a mail server.

This is the third step of a multi-part mail server setup series. Whereas this guide will focus on the Dovecot setup itself, the next guide in the series covers how to update your Postfix configuration to have it receive mail from the internet, and hand it over to Dovecot for delivery.

## Prerequisites

 - An LDAP directory on `my_server`, following [LDAP directory services with OpenLDAP on FreeBSD](freebsd-ldap.md), with at least one person with a local mailbox, such as `amy@my_domain.tld`.
 - A wildcard certificate for `my_domain.tld` on `my_server`, following [SSL/TLS certificates with Let’s Encrypt on FreeBSD](freebsd-ssl-tls-lets-encrypt.md).
 - A firewall configured with `pf`, following [Configuring firewall with `pf` on FreeBSD](freebsd-firewall.md).


## General approach for mailboxes

**Virtual mailboxes.** The people who have a mailbox are entries in the LDAP directory, not accounts on the machine. All of their mailboxes belong to a single dedicated system account, `virtual_mail`, under `/var/mail/virtual`.

**Passwords never leave the directory.** Dovecot checks a password by binding to the LDAP directory as that person, since Dovecot’s own service account for LDAP can’t actually read anyone’s password hash.

**A single configuration file.** The `homelab-documentation` repository ships one complete `dovecot.conf`, used through a symbolic link. Later guides in the series add small fragments of their own alongside it. The only file that stays local is the one holding the password of Dovecot’s service account for LDAP.

**Encrypted connections only.** Mail clients reach Dovecot over IMAP with implicit TLS, on port 993; it’s the only port this guide opens in the firewall.


## Install Dovecot

If you’re using `poudriere` following [this guide](freebsd-poudriere.md), then add Dovecot to the list of packages built by `poudriere`.

```console
# cat << EOF >> /usr/local/etc/poudriere.d/pkglist
mail/dovecot24
EOF
```

Dovecot’s package doesn’t support LDAP by default, so turn on its `LDAP` option. [^1]

[^1]: See [Add a new package](freebsd-poudriere.md#add-a-new-package) in the `poudriere` guide for how to look up a port’s options.

```console
# cat << EOF >> /usr/local/etc/poudriere.d/make.conf

# mail/dovecot24: find and authenticate mailbox users in LDAP
mail_dovecot24_SET+=LDAP
EOF
```

And build your packages again.

```console
# poudriere bulk \
    -j my_poudriere-arm64-15-1 \
    -p 2026Q3 \
    -f /usr/local/etc/poudriere.d/pkglist
```

Finally, on `my_server`, install the package.

```console
# pkg install dovecot24
```

The package creates the `dovecot` and `dovenull` users and groups, which Dovecot’s own processes run as, and installs a sample configuration file in `/usr/local/etc/dovecot`.


## Create the account owning the mailboxes

Create a dedicated user and group to own every mailbox, with a fixed ID of 517. [^2]

[^2]: Any unused ID works, as long as it’s at least 500, the lowest user ID Dovecot accepts by default. 517 is free in the ports tree’s list of reserved IDs, in `/usr/ports/UIDs` and `/usr/ports/GIDs`, so no package will ever try to claim it. A fixed ID also keeps file ownership intact when you move mailboxes from one server to another.

```console
# pw groupadd virtual_mail -g 517
# pw useradd virtual_mail -u 517 -g virtual_mail \
    -c "Virtual Mail Administrator" \
    -d /var/mail/virtual -s /usr/sbin/nologin
```

Then create the directory for the mailboxes.

```console
# install -d -o virtual_mail -g virtual_mail -m 0700 /var/mail/virtual
```


## Create Dovecot’s service account in the LDAP directory

Create a service account for Dovecot, allowed to find people’s entries and to check their passwords, as shown in the [LDAP guide](freebsd-ldap.md#service-accounts). The script prompts for the account’s password.

```console
# ldap_create_user --system --cn "dovecot"                          \
                   --capability "user-authenticators"               \
                   --capability "mail-routing-readers"
```

Dovecot connects to the directory over the network rather than over its Unix socket, so this account needs a password. Store it in a file only `root` can read.

```console
# install -m 0600 /dev/null /usr/local/etc/dovecot/ldap-password
# vim /usr/local/etc/dovecot/ldap-password
```

It’s important to remove any trailing newline in this file, which you can do easily with this `perl` command.

```console
# perl -pi -e 'chomp if eof' /usr/local/etc/dovecot/ldap-password
```


## Configure Dovecot

Point a symbolic link at [the configuration file](dovecot/usr/local/etc/dovecot/dovecot.conf) in the `homelab-documentation` repository.

```console
# cd /usr/local/etc/dovecot
# ln -s ../../../../homelab-documentation/freebsd-server/dovecot/usr/local/etc/dovecot/dovecot.conf
```

Here are some of the important parts of this `dovecot.conf` file.

Each mailbox lives in its own directory, named after the domain and local part of the address, with one file per message.

```
mail_driver = sdbox
mail_home = /var/mail/virtual/%{user | domain}/%{user | username}
mail_path = ~/mail
```

Dovecot connects to the LDAP directory with StartTLS, as its service account, with the password from the file created above.

```
ldap_uris = ldap://my_server.my_domain.tld
ldap_starttls = yes
ldap_auth_dn = cn=dovecot,ou=users,ou=system,o=homelab
ldap_auth_dn_password = </usr/local/etc/dovecot/ldap-password
```

Passwords are checked by binding as the person logging in. Entries with a local mailbox can log in, and so can accounts that only submit mail, such as a scanner.

```
passdb ldap {
    bind = yes
    filter = (&(mail=%{user})(|(!(mailRoutingAddress=*))(objectClass=virtualMailSender)))
}
```

Only entries with a local mailbox are users, which doesn’t include forwarding entries and accounts that only submit mail.

```
userdb ldap {
    filter = (&(mail=%{user})(!(mailRoutingAddress=*)))
    [...]
}
```

People log in with their `mail` address, and only that one: an alias, or the entry’s own `uid`, is refused. [^3]

[^3]: The name of a mailbox follows the `mail` address, so changing someone’s `mail` address later moves them to a new, empty mailbox, unless you rename their mailbox directory along with it.

Manually edit the certificate paths and the host name in `ldap_uris` to use your own domain. [^4]

[^4]: For such private edits to configuration files used from the `homelab-documentation` repository with a symbolic link, please consider following the recommended approach for [private configuration tweaks on a dedicated branch](freebsd-private-configuration-tweaks.md#create-a-machine-specific-branch).


## Enable and start Dovecot

Check the configuration first; the following command prints nothing if the configuration is valid, or the file and line of the first error otherwise.

```console
# doveconf -n > /dev/null
```

Enable the `dovecot` service. [^5]

[^5]: As shown in [Modular system configuration on FreeBSD](freebsd-modular-system-configuration.md).

```console
# cat << EOF > /usr/local/etc/rc.conf.d/dovecot
# /usr/local/etc/rc.conf.d/dovecot: system configuration for dovecot

dovecot_enable="YES"
EOF
```

Then start the `dovecot` service.

```console
# service dovecot start
```


## Firewall configuration for Dovecot

Make sure `imaps`, the service name for port 993, is part of `tcp_services` in `/etc/pf.conf`, as in the [sample configuration file](freebsd-firewall.md#sample-pfconf-configuration-file), and reload `pf` rules.

```console
# service pf reload
```

Dovecot also listens on port 143, for IMAP with StartTLS, but that port stays closed in the firewall.


## Confirm correct behavior

A wrong password and an unknown user produce the same answer, on purpose, so that nobody can find out which addresses exist. Run each authentication test below twice: once with the right password, and once with a wrong one.

### Only mailbox holders are users

List every user Dovecot knows about.

```console
# doveadm user '*'
amy@my_domain.tld
noam@my_domain.tld
```

It should list exactly the people with a local mailbox: no service accounts, no aliases, and no forwarding entries.

Then look up a single user.

```console
# doveadm user amy@my_domain.tld
field	value
uid	virtual_mail
gid	virtual_mail
home	/var/mail/virtual/my_domain.tld/amy
mail_path	/var/mail/virtual/my_domain.tld/amy/mail
```

Every field comes from `dovecot.conf` rather than from the directory: the lookup only decides whether the user exists, and the mailbox follows from the address.

### Authentication

Check a password for a person with a mailbox.

```console
# doveadm auth test amy@my_domain.tld
Password: 
passdb: amy@my_domain.tld auth succeeded
extra fields:
  user=amy@my_domain.tld
```

Try the same with one of their aliases, or with their bare `uid`: Dovecot should refuse it, even with the right password.

An account that only submits mail, such as the scanner from the LDAP guide, should authenticate, but have no mailbox.

```console
# doveadm auth test scanner@my_domain.tld
Password: 
passdb: scanner@my_domain.tld auth succeeded
extra fields:
  user=scanner@my_domain.tld
# doveadm user scanner@my_domain.tld

userdb lookup: user scanner@my_domain.tld doesn't exist
field	value
```

### IMAP login from a workstation

From your workstation, connect to Dovecot on port 993.

```console
$ openssl s_client -connect my_server.my_domain.tld:993 -crlf -quiet -verify_return_error
Connecting to 89.67.45.123
depth=3 C=US, O=Internet Security Research Group, CN=ISRG Root X2
verify return:1
depth=2 C=US, O=ISRG, CN=Root YE
verify return:1
depth=1 C=US, O=Let's Encrypt, CN=YE2
verify return:1
depth=0 CN=my_domain.tld
verify return:1
* OK [CAPABILITY IMAP4rev1 LOGIN-REFERRALS ID ENABLE IDLE SASL-IR LITERAL+ AUTH=PLAIN AUTH=LOGIN] Dovecot ready.
```

Commands start with a tag, such as `a`, which Dovecot repeats in its answer. Log in.

```console
a LOGIN amy@my_domain.tld "amy_password"
a OK [CAPABILITY IMAP4rev1 SASL-IR LOGIN-REFERRALS ID ENABLE IDLE SORT SORT=DISPLAY THREAD=REFERENCES THREAD=REFS THREAD=ORDEREDSUBJECT MULTIAPPEND URL-PARTIAL CATENATE UNSELECT CHILDREN NAMESPACE UIDPLUS LIST-EXTENDED I18NLEVEL=1 CONDSTORE QRESYNC ESEARCH ESORT SEARCHRES WITHIN CONTEXT=SEARCH LIST-STATUS BINARY MOVE REPLACE SNIPPET=FUZZY PREVIEW=FUZZY PREVIEW SPECIAL-USE STATUS=SIZE SAVEDATE COMPRESS=DEFLATE INPROGRESS NOTIFY LITERAL+] Logged in
```

List the folders.

```console
b LIST "" "*"
* LIST (\HasNoChildren \Drafts) "/" Drafts
* LIST (\HasNoChildren \Junk) "/" Spam
* LIST (\HasNoChildren \Trash) "/" Trash
* LIST (\HasNoChildren \Sent) "/" Sent
* LIST (\HasNoChildren) "/" INBOX
b OK List completed (0.002 + 0.000 + 0.001 secs).
```

The folders Dovecot creates on first login should all be there: `Drafts`, `Spam`, `Trash` and `Sent`, along with `INBOX`.

Log out.

```console
c LOGOUT
* BYE Logging out
c OK Logout completed (0.001 + 0.000 secs).
```

If you look at your server logs in `/var/log/maillog` on `my_server`, you should see lines similar to these (date and time omitted).

```
dovecot[27685]: imap-login: Logged in: user=<amy@my_domain.tld>, method=PLAIN, rip=198.51.100.27, lip=89.67.45.123, mpid=31141, TLS, session=<AwfrQnhhIOEKABQE>
dovecot[27685]: imap(amy@my_domain.tld)<31141><AwfrQnhhIOEKABQE>: Disconnected: Logged out in=23 out=768 deleted=0 expunged=0 trashed=0 hdr_count=0 hdr_bytes=0 body_count=0 body_bytes=0
```

On `my_server`, the mailbox now exists on disk, owned by `virtual_mail`.

```console
# ls -l /var/mail/virtual/my_domain.tld
total 1
drwx------  3 virtual_mail virtual_mail 3 Nov 29 22:09 amy
```

And with that, you’re now ready for the next step, where you’ll update your Postfix configuration to have it hand over incoming mail to Dovecot for delivery.
