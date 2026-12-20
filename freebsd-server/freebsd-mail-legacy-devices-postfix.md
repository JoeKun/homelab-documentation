# Mail from legacy devices on the LAN with Postfix on FreeBSD

In a typical home or small office setting, you may have devices that send mail, such as a multifunction printer emailing its scans. However, sometimes those devices have firmware that is too old to negotiate a TLS connection with a modern mail server.

This happened to me with my HP LaserJet Pro [^1], whose latest firmware is only capable of sending mail via TLS 1.2 with DHE-RSA or static RSA cipher suites. If your mail server uses a [modern Let’s Encrypt certificate](freebsd-ssl-tls-lets-encrypt.md) generated with default options for an ACME client like `certbot`, it will have an ECDSA key, which then leads to the device failing to negotiate a secure connection with the mail server.

[^1]: To be more specific, the exact model of my multifunction printer is: HP Color LaserJet Pro MFP M479fdw.

This guide covers an approach to solving this mismatch between a legacy device and a modern mail server, by adding a dedicated submission service for such devices, reachable from the local area network only, so the public submission ports don’t have to be weakened to accommodate them.

This is the sixth step of a multi-part mail server setup series.

## Prerequisites

 - Postfix on `my_server`, receiving and submitting mail for your domains, and forwarding it, following [Receiving and submitting mail with Postfix on FreeBSD](freebsd-receiving-and-submitting-mail-postfix.md) and [Forwarding mail to external addresses with PostSRSd on FreeBSD](freebsd-mail-forwarding-postsrsd.md).
 - An entry in the LDAP directory that can log in to send mail without having a mailbox, such as `scanner@my_domain.tld` from [LDAP directory services with OpenLDAP on FreeBSD](freebsd-ldap.md#people-and-aliases). Make sure its password is unique and random, and only use it for this specific purpose of emailing scans.
 - A fixed address for the device on the local area network, such as `10.0.0.40`, through a DHCP reservation on your router.
 - A firewall configured with `pf`, following [Configuring firewall with `pf` on FreeBSD](freebsd-firewall.md).


## General approach for legacy devices

**The public ports stay as they are.** Serving an RSA certificate at the level of the mail server, alongside the ECDSA one, would work, but it comes with several drawbacks. It would open ports 587 and 465 to static RSA key exchange for any client on the internet, and add a second certificate to renew for a single device. It would also hold you back from tightening your encryption support later, such as to require connections using TLS 1.3.

**A separate port, for specific legacy devices on the local area network.** Postfix listens on port 2587 without offering TLS at all, so that legacy devices can authenticate and send mail without it. The router never forwards this port, and `pf` only lets specific legacy devices reach it with an allow-list of IP addresses.

**Authentication is still required.** An address restriction alone can be spoofed on the local area network, and anything passing as the device could then send as any address in your domains. Since it has to log in, the device can only send as itself, exactly as on the public submission ports.

**The cost is a password in clear text on the local area network.** SASL `PLAIN` and `LOGIN` only encode the password, so the scanner’s password and its scans cross the network unencrypted between the device and `my_server`. That’s why the scanner gets a password of its own, which can’t be used for anything else. However, the relay leg from `my_server` to the internet, through the mail relay in `my_vps`, stays encrypted.


## Configure Postfix

### Postfix service changes in `master.cf`

Add a service on port 2587, copied from the `submission` service, without TLS, and allowing logins without it. Like the other submission ports, it uses the `cleanup-no-srs` service from [the previous guide](freebsd-mail-forwarding-postsrsd.md#postfix-service-changes-in-mastercf), since the device always sends as one of your own addresses.

```console
# postconf -M 2587/inet="2587 inet n - n - - smtpd"
# postconf -P 2587/inet/syslog_name=postfix/legacy-submission
# postconf -P 2587/inet/smtpd_tls_security_level=none
# postconf -P 2587/inet/smtpd_sasl_auth_enable=yes
# postconf -P 2587/inet/smtpd_tls_auth_only=no
# postconf -P 2587/inet/smtpd_client_restrictions=permit_sasl_authenticated,reject
# postconf -P '2587/inet/smtpd_sender_restrictions=$submission_sender_restrictions'
# postconf -P 2587/inet/cleanup_service_name=cleanup-no-srs
```

Check the new entry with `postconf -M`; you should see output similar to this.

```console
# postconf -M 2587/inet
2587       inet  n       -       n       -       -       smtpd -o syslog_name=postfix/legacy-submission -o smtpd_tls_security_level=none -o smtpd_sasl_auth_enable=yes -o smtpd_tls_auth_only=no -o smtpd_client_restrictions=permit_sasl_authenticated,reject -o smtpd_sender_restrictions=$submission_sender_restrictions -o cleanup_service_name=cleanup-no-srs
```

Nothing changes in Dovecot. Its `auth_allow_cleartext` setting only applies to its own login processes, such as for IMAP, while Postfix talks to its authentication service directly. So `smtpd_tls_auth_only = yes` in `main.cf` is what requires TLS before logging in on the public ports for submitting mail, and this service is the only one that turns it off.

### Reload Postfix

Check the configuration, then reload Postfix.

```console
# postfix check
# service postfix reload
```

Postfix should now listen on port 2587 too.

```console
# sockstat -4 -l -p 2587
USER   COMMAND    PID   FD  PROTO  LOCAL ADDRESS         FOREIGN ADDRESS
root   master     47801 21  tcp4   *:2587                *:*
```


## Firewall

In `/etc/pf.conf`, add a variable for the new port, right after `icmp_types`, as in the [sample configuration file](firewall/etc/pf.conf).

```ini
# Port for custom mail service for legacy devices on the local area network
# that submit mail without TLS.
legacy_mail_tcp_port = "2587"
```

Add another one for legacy devices, right after `lan_subnet`.

```ini
# Legacy devices on the local area network that submit mail without TLS.
legacy_mail_devices = "{10.0.0.40}"
```

And let them reach that port, right after the rules for the local area network.

```ini
# Allow legacy devices on the local area network to submit mail without TLS.
pass in quick on $ext_if proto tcp from $legacy_mail_devices to any port $legacy_mail_tcp_port
```

Then reload the `pf` rules.

```console
# service pf reload
```


## Configure the device

In the device’s settings for outgoing mail, use the address of `my_server` on the local area network, such as `10.0.0.100`, rather than its public host name. The device then connects to `my_server` directly, without going through the router, and Postfix sees its real address. A host name that only resolves on your local area network works too.

| Setting        | Value                   |
|----------------|-------------------------|
| Server         | `10.0.0.100`            |
| Port           | `2587`                  |
| SSL/TLS        | Off, wherever offered   |
| Authentication | On                      |
| Username       | `scanner@my_domain.tld` |
| Sender address | `scanner@my_domain.tld` |

Your device may keep separate settings for outgoing mail for each of its features. For example, on the HP multifunction printer mentioned above, the settings under *Settings › Email Alerts* only apply to the device’s own alerts; scans use their own under *Scan › Scan to Email › Outgoing Email Profiles*.


## Confirm correct behavior

### A scan reaches its destination

From the device, send a scan to an external address, such as `john@external-domain.tld`. It should arrive with `scanner@my_domain.tld` as its `Return-Path`, and the earliest `Received` header, at the bottom, shows the login from the device’s own address on the local area network.

```
Return-Path: <scanner@my_domain.tld>
[…]
Authentication-Results: mx.google.com;
       spf=pass (google.com: domain of scanner@my_domain.tld designates 45.123.89.67 as permitted sender) smtp.mailfrom=scanner@my_domain.tld
[…]
Received: from scanner (scanner.home [10.0.0.40])
	by my_server.my_domain.tld (Postfix) with ESMTPA id 7A079B27
	for <john@external-domain.tld>; Sun, 20 Dec 2026 11:36:35 -0800 (PST)
From: Home Scanner <scanner@my_domain.tld>
```

In `/var/log/maillog`, the login shows up under the service’s own `syslog_name`.

```
postfix/legacy-submission/smtpd[21501]: 7A079B27: client=scanner.home[10.0.0.40], sasl_method=PLAIN, sasl_username=scanner@my_domain.tld
```

Some features of a device may still attempt a TLS handshake first, even with every TLS option turned off, then reconnect without it. On the HP multifunction printer mentioned above, its own email alerts do this, though its scans don’t. Each such message then also logs a first connection that fails right away, with the binary start of the handshake. This is harmless.

```
postfix/legacy-submission/smtpd[52914]: improper command pipelining after CONNECT from scanner.home[10.0.0.40]: \026\003\001\000\231\001\000\000\225\003\003[…]
```

### Other addresses can’t connect

From any other machine on the local area network, a connection to port 2587 should time out, since `pf` drops it.

```console
% nc -v -w 5 10.0.0.100 2587
nc: connectx to 10.0.0.100 port 2587 (tcp) failed: Operation timed out
```
