# Scanning mail for viruses with ClamAV on FreeBSD

A solid mail server uses content filtering not only to detect spam and avoid it being delivered or relayed, but also to detect malicious attachments like viruses. This guide enhances an existing Rspamd setup to scan every message for viruses with [ClamAV](https://www.clamav.net), an open-source antivirus engine.

This is the ninth step of a multipart mail server setup series.

## Prerequisites

 - Rspamd on `my_server`, following [Spam filtering with Rspamd on FreeBSD](freebsd-spam-filtering-rspamd.md).
 - Around 4 GB of memory to spare, since ClamAV keeps all of its signatures in memory, and briefly holds two copies of them when they’re updated.


## General approach for virus scanning

**Rspamd asks ClamAV about each message.** Postfix already hands every message to Rspamd, so its configuration doesn’t change. This covers mail your users send as well as mail they receive.

**Known viruses are refused.** When a message matches one of ClamAV’s official signatures, it’s refused while the sender is still connected, whatever else Rspamd thinks of it.

**Third-party signatures only mark a message as spam.** They catch more of the malware and phishing sent by email, but are also more likely to be wrong. An incoming message matching one of them goes to the Spam folder, where its recipient can still find it.


## Install ClamAV

If you’re using `poudriere` following [this guide](freebsd-poudriere.md), then add ClamAV to the list of packages built by `poudriere`, along with a script that downloads third-party signatures.

```console
# cat << EOF >> /usr/local/etc/poudriere.d/pkglist
security/clamav
security/clamav-unofficial-sigs
EOF
```

And build your packages again. ClamAV depends on Rust, so this can take a while.

```console
# poudriere bulk \
    -j my_poudriere-arm64-15-2 \
    -p 2026Q4 \
    -f /usr/local/etc/poudriere.d/pkglist
```

Finally, on `my_server`, install the package for ClamAV itself.

```console
# pkg install clamav
```


## Configure ClamAV

ClamAV comes with two services: `clamd` scans files and messages, and `freshclam` keeps the official signatures up to date.

By default, any user on the machine can talk to `clamd` through its Unix socket. Restrict it to members of the `clamav` group, and add Rspamd to that group.

```console
# cd /usr/local/etc
# sed -i '' 's/^#LocalSocketMode 660$/LocalSocketMode 660/' clamd.conf
# pw group mod clamav -m rspamd
```

Enable both services by creating symbolic links to the provided system configuration files for [`clamd`](clamav/usr/local/etc/rc.conf.d/clamav_clamd) and [`freshclam`](clamav/usr/local/etc/rc.conf.d/clamav_freshclam).

```console
# cd /usr/local/etc/rc.conf.d
# ln -s ../../../../homelab-documentation/freebsd-server/clamav/usr/local/etc/rc.conf.d/clamav_clamd
# ln -s ../../../../homelab-documentation/freebsd-server/clamav/usr/local/etc/rc.conf.d/clamav_freshclam
```

`clamd` refuses to start without any signatures, so download them once by hand, then start both services.

```console
# freshclam
# service clamav_clamd start
# service clamav_freshclam start
```

Check that `clamd` recognizes the [EICAR test file](https://www.eicar.org/download-anti-malware-testfile/), a harmless file that every antivirus detects on purpose.

```console
# fetch -q -o - https://secure.eicar.org/eicar.com.txt | clamdscan -
stream: Eicar-Test-Signature FOUND

----------- SCAN SUMMARY -----------
Infected files: 1
Time: 1.141 sec (0 m 1 s)
Start Date: 2026:12:22 22:12:02
End Date:   2026:12:22 22:12:04
```


## Add third-party signatures

Install the package for the script that downloads third-party signatures.

```console
# pkg install clamav-unofficial-sigs
```

The script supports many sources, and enables all of them by default. Only keep [Sanesecurity](https://www.sanesecurity.com), whose signatures are made for email. Most of the others require an account, or look for compromised websites instead.

```console
# cat << EOF >> /usr/local/etc/clamav-unofficial-sigs/user.conf

additional_enabled="no"
interserver_enabled="no"
linuxmalwaredetect_enabled="no"
malwareexpert_enabled="no"
malwarepatrol_enabled="no"
securiteinfo_enabled="no"
urlhaus_enabled="no"
yararulesproject_enabled="no"

clamd_restart_opt="service clamav_clamd restart"

logging_enabled="yes"
log_file_path="/var/log/clamav"
log_file_name="clamav-unofficial-sigs.log"

user_configuration_complete="yes"
EOF
```

The script falls back to `clamd_restart_opt` when `clamd` doesn’t respond, and the package’s own value for it uses the wrong service name.

To avoid the script’s log file growing indefinitely, make sure to add support for rotating it with a new [`clamav-unofficial-sigs`-specific configuration file](clamav/usr/local/etc/newsyslog.conf.d/clamav-unofficial-sigs.conf) for `newsyslog`.

```console
# cd /usr/local/etc/newsyslog.conf.d
# ln -s ../../../../homelab-documentation/freebsd-server/clamav/usr/local/etc/newsyslog.conf.d/clamav-unofficial-sigs.conf
```

Download the signatures once by hand. The script checks each file, then tells `clamd` to load them.

```console
# clamav-unofficial-sigs.sh
```

Check that `clamd` recognizes one of Sanesecurity’s test signatures, and that its name ends with `.UNOFFICIAL`.

```console
# echo 'body_rrg63Uhj2UCyECcruX7D83A4qd5UA5vnlgwJp6b6fmPZ0ajdjkwjnSSDfsdfsdfnwerd' | clamdscan -
stream: YARA.Sanesecurity_TestSig_Type4_Bdy_3.UNOFFICIAL FOUND

----------- SCAN SUMMARY -----------
Infected files: 1
Time: 0.021 sec (0 m 0 s)
Start Date: 2026:12:22 22:36:08
End Date:   2026:12:22 22:36:08
```

Assuming you [set up hourly periodic scripts](freebsd-modular-periodic-scripts-configuration.md#hourly-periodic-scripts), you can keep these signatures up to date with the [`500.clamav-unofficial-sigs-update`](clamav/usr/local/etc/periodic/hourly/500.clamav-unofficial-sigs-update) periodic script, and the [`clamav-unofficial-sigs-update.conf`](clamav/usr/local/etc/periodic.conf.d/clamav-unofficial-sigs-update.conf) file that enables it.

```console
# cd /usr/local/etc/periodic/hourly
# ln -s ../../../../../homelab-documentation/freebsd-server/clamav/usr/local/etc/periodic/hourly/500.clamav-unofficial-sigs-update

# cd /usr/local/etc/periodic.conf.d
# ln -s ../../../../homelab-documentation/freebsd-server/clamav/usr/local/etc/periodic.conf.d/clamav-unofficial-sigs-update.conf
```

It runs every hour, but only contacts Sanesecurity every two hours, and only prints errors, so `root` doesn’t get an email every hour. Everything else it reports, including failed downloads, only goes to `/var/log/clamav/clamav-unofficial-sigs.log`.


## Configure Rspamd

Link three more [configuration fragments](clamav/usr/local/etc/rspamd/local.d) into Rspamd’s `local.d` directory.

```console
# cd /usr/local/etc/rspamd/local.d
# for file_name in antivirus.conf antivirus_group.conf force_actions.conf; \
  do \
      ln -s ../../../../../homelab-documentation/freebsd-server/clamav/usr/local/etc/rspamd/local.d/${file_name}; \
  done
```

In [`antivirus.conf`](clamav/usr/local/etc/rspamd/local.d/antivirus.conf), Rspamd is told to send each message to `clamd`. ClamAV ends the name of every third-party signature with `.UNOFFICIAL`, so a match from one of them gets a symbol of its own.

```
symbol = "CLAM_VIRUS";
patterns {
    CLAM_VIRUS_UNOFFICIAL = '\.UNOFFICIAL$';
}
```

In [`force_actions.conf`](clamav/usr/local/etc/rspamd/local.d/force_actions.conf), a rule refuses any message matching an official signature. Without it, a virus from a sender with a good reputation could end up with a score low enough to be accepted.

```
REJECT_VIRUS {
    action = "reject";
    expression = "CLAM_VIRUS";
    message = "Virus found";
}
```

In [`antivirus_group.conf`](clamav/usr/local/etc/rspamd/local.d/antivirus_group.conf), a match from a third-party signature gets 8 points. That’s more than the 6 Rspamd needs to mark a message as spam, but less than the 15 it needs to refuse it. Such a message can still be refused if it looks like spam in other ways.

```
"CLAM_VIRUS_UNOFFICIAL" {
    weight = 8.0;
}
```

By default, if `clamd` is down, Rspamd delivers mail without scanning it for viruses.

Check the configuration, then restart Rspamd.

```console
# service rspamd configtest
# service rspamd restart
```


## Confirm correct behavior

### A known virus is refused

Download the [EICAR test file](https://www.eicar.org/download-anti-malware-testfile/) on your workstation. From Amy’s account, send Noam a message with this file attached. Don’t use an external account for this test, since its provider may refuse to send the file in the first place.

Your mail client should report that the server refused the message. In `/var/log/maillog`, Postfix logs the rejection from Rspamd’s milter.

```
postfix/cleanup[55907]: 311931A24: milter-reject: END-OF-MESSAGE from workstation.home[10.0.0.20]: 5.7.1 Virus found; from=<amy@my_domain.tld> to=<noam@my_domain.tld> proto=ESMTP helo=<smtpclient.apple>
```

### A third-party signature marks a message as spam

From an external account, such as `john@external-domain.tld`, send Amy a message whose body is the same test signature as before.

```
body_rrg63Uhj2UCyECcruX7D83A4qd5UA5vnlgwJp6b6fmPZ0ajdjkwjnSSDfsdfsdfnwerd
```

The message should arrive in Amy’s Spam folder. It may take several minutes, since Rspamd is likely to greylist it first. In `/var/log/maillog`, Dovecot logs the message being filed there.

```
dovecot[20054]: lmtp(amy@my_domain.tld)<64456><VKjHH5p+K2vI+wAAcxECVg>: sieve: msgid=<83B6827C-A317-4528-8FD5-9C8E1664184F@external-domain.tld>: fileinto action: stored mail into mailbox 'Spam'
```

And with that, every message your server handles is checked for viruses, on its way in and on its way out.
