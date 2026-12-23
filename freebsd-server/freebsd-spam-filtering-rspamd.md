# Spam filtering with Rspamd on FreeBSD

A mail server that accepts mail from the internet is bound to receive far more spam than anything else. To mitigate this problem, it’s desirable to stop spam from coming in when it’s obvious, to keep it out of users’ inbox folders when it’s merely likely, and to have the spam filter learn from the users’ individual preferences when it gets either wrong.

This guide covers a way to set this up with [Rspamd](https://rspamd.com), which checks every message Postfix receives against blocklists, sender authentication records, and statistical classifiers trained on your own mail.

This is the eighth step of a multipart mail server setup series. It includes two phases, each ending with its own checks: the first filters mail and learns from every user at once, and the second teaches Rspamd each user’s own idea of spam.

## Prerequisites

 - Postfix on `my_server`, receiving, submitting and forwarding mail, as shown in the following guides:
	 - [Receiving and submitting mail with Postfix on FreeBSD](freebsd-receiving-and-submitting-mail-postfix.md);
	 - [Forwarding mail to external addresses with PostSRSd on FreeBSD](freebsd-mail-forwarding-postsrsd.md);
	 - [Mail from legacy devices on the LAN with Postfix on FreeBSD](freebsd-mail-legacy-devices-postfix.md).
 - Dovecot on `my_server`, with Sieve, as shown in the following guides:
	 - [Mailboxes with Dovecot on FreeBSD](freebsd-mailboxes-dovecot.md);
	 - [Server-side mail rules with Sieve on FreeBSD](freebsd-mail-rules-sieve.md).
 - Redis, following [In-memory data store with Redis on FreeBSD](freebsd-redis.md).
 - `nginx`, following [Web server with `nginx` and PHP on FreeBSD](freebsd-web-server-nginx-php.md), for Rspamd’s web UI.


## General approach for spam filtering

**Spam is judged while the sender is still connected.** Postfix hands each message to Rspamd before accepting it, so a message that is certainly spam is refused outright, and the sending server, not yours, is left holding it. Mail that is only likely spam is accepted, with a header flagging it as such.

**Likely spam goes to the Spam folder.** A global Sieve script runs before each user’s own rules, and files any message carrying that header into the user’s Spam folder.

**Suspicious mail may have to wait.** When a message looks somewhat suspicious, Rspamd asks the sending server to try again a few minutes later, which is a technique known as *greylisting*. Legitimate servers try again, but many spammers don’t bother.

**Users teach the filter by moving mail.** Moving a message into the Spam folder tells Rspamd it missed some spam, and moving one out tells it the opposite. This works from any mail client, without any plugin.

**Blocklists through Spamhaus’s free service.** Rspamd’s built-in Spamhaus checks go through public mirrors, which refuse queries sent through a public or forwarding DNS resolver. However, Spamhaus offers the Blocklists via DNS Query product, formerly known as the Data Query Service (DQS); it works through any resolver, with a personal query key, adds two lists the mirrors don’t serve, and it’s free.

**Each service gets its own Redis instance.** Rspamd keeps its state in a main Redis instance, and what its classifiers have learned in separate Redis instances, so that a cache filling up never evicts what took months to learn.


## Install Rspamd

If you’re using `poudriere` following [this guide](freebsd-poudriere.md), then add Rspamd to the list of packages built by `poudriere`.

```console
# cat << EOF >> /usr/local/etc/poudriere.d/pkglist
mail/rspamd
EOF
```

And build your packages again.

```console
# poudriere bulk \
    -j my_poudriere-arm64-15-2 \
    -p 2026Q4 \
    -f /usr/local/etc/poudriere.d/pkglist
```

Finally, on `my_server`, install the package.

```console
# pkg install rspamd
```

The package creates the `rspamd` user and group, and installs Rspamd’s default configuration under `/usr/local/etc/rspamd`. Leave those files as they are: everything below goes into its `local.d` directory, whose files Rspamd merges into its defaults, and into `override.d`, whose settings replace them.


## Redis instances for Rspamd

Following the [Redis guide](freebsd-redis.md), add two instances: one shared by Rspamd’s modules, and one for its Bayes classifier.

```console
# mkdir /var/db/redis/rspamd /var/db/redis/rspamd-bayes
# chown redis:redis /var/db/redis/rspamd /var/db/redis/rspamd-bayes

# cd /usr/local/etc
# ln -s ../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/redis-rspamd.conf
# ln -s ../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/redis-rspamd-bayes.conf

# cd /usr/local/etc/newsyslog.conf.d
# ln -s ../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/newsyslog.conf.d/redis-rspamd.conf
# ln -s ../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/newsyslog.conf.d/redis-rspamd-bayes.conf

# cd /usr/local/etc/rc.conf.d/redis
# ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rc.conf.d/redis/rspamd
# ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rc.conf.d/redis/rspamd-bayes
```

The [Bayes instance](rspamd/usr/local/etc/redis-rspamd-bayes.conf) gets more memory than the [shared one](rspamd/usr/local/etc/redis-rspamd.conf), since the classifier keeps counts for every word it has seen in your mail, while the other modules mostly keep short-lived data.

Let Rspamd reach both sockets, then start the two instances.

```console
# pw group mod redis -m rspamd
# service redis start rspamd
# service redis start rspamd-bayes
```


## Obtain a query key for Spamhaus Blocklists via DNS Query

Sign up for Spamhaus’s free Blocklists via DNS Query product [here](https://www.spamhaus.com/data-access/free-data-query-service/). It’s meant for individuals and small non-commercial organizations, as long as you stay under 100,000 queries a day, which a home server is nowhere near.

Your account comes with a query key, which you’ll need in the next section. Spamhaus can revoke it if your contact details go stale, so keep them up to date in its customer portal.


## Configure Rspamd

### Configuration files

Link [Rspamd’s configuration fragments](rspamd/usr/local/etc/rspamd/local.d) into its `local.d` directory.

```console
# cd /usr/local/etc/rspamd/local.d
# for file_name in worker-proxy.inc worker-normal.inc worker-controller.inc \
                   redis.conf classifier-bayes.conf replies.conf \
                   rbl.conf rbl_group.conf; \
  do \
      ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rspamd/local.d/${file_name}; \
  done
```

Here are some of the important parts of these fragments.

In [`worker-proxy.inc`](rspamd/usr/local/etc/rspamd/local.d/worker-proxy.inc), a Unix socket is defined for a milter that Postfix uses to talk to Rspamd’s proxy worker. The proxy scans each message itself, which is enough for a small server, so the separate scanning worker is turned off.

```
bind_socket = "/var/run/rspamd/milter.sock mode=0660 owner=rspamd group=rspamd";

upstream "local" {
    self_scan = yes;
}
```

In [`worker-controller.inc`](rspamd/usr/local/etc/rspamd/local.d/worker-controller.inc), two sockets are defined for Rspamd’s controller. The one on the loopback interface serves the web UI, for `nginx` to proxy, whereas the second one is a socket for Dovecot to report the messages users move. Rspamd lets anyone who can open that socket in without a password, so besides `rspamd` itself, only Dovecot’s `virtual_mail` account can use it.

```
bind_socket = "127.0.0.1:11334";
bind_socket = "/var/run/rspamd/controller.sock mode=0660 owner=rspamd group=virtual_mail";
```

In [`classifier-bayes.conf`](rspamd/usr/local/etc/rspamd/local.d/classifier-bayes.conf), a Bayes classifier is defined to learn both from messages that score clearly as spam or as ham, and from what users teach it. It stores its learnings in its own Redis instance.

```
backend = "redis";
servers = "/var/run/redis/rspamd-bayes.sock";
autolearn = true;
```

In [`rbl.conf`](rspamd/usr/local/etc/rspamd/local.d/rbl.conf), several blocklist rules are defined, adapted from [Spamhaus’s own rules for Rspamd](https://github.com/spamhaus/rspamd-dqs). Rspamd already checks ZEN and the DBL (Domain Blocklist), so its own rules only need their zones changed to the Blocklists via DNS Query product, whose zone names start with your query key; Rspamd fills it in from a private environment file that includes your secrets, outside of the repository.

```
spamhaus {
    rbl = "{= key =}.zen.dq.spamhaus.net";
}
DBL {
    rbl = "{= key =}.dbl.dq.spamhaus.net";
}
```

The other rules add what the free service offers on top:
 - AuthBL (Authentication Blocklist): addresses guessing passwords;
 - ZRD (Zero Reputation Domains): domains first seen in the last 24 hours;
 - and a few more places to look for listed domains and addresses.

Their scores are defined in [`rbl_group.conf`](rspamd/usr/local/etc/rspamd/local.d/rbl_group.conf), set to the values Spamhaus recommends.

### Secrets

The configuration needs two secrets, which stay out of the repository: your Spamhaus query key, and the hash of a password for the web UI.

Copy the provided [`rspamd.env`](rspamd/usr/local/etc/rspamd/rspamd.env) file, rather than linking to it, and make the copy readable by `root` only.

```console
# cd /usr/local/etc/rspamd
# cp -v /homelab-documentation/freebsd-server/rspamd/usr/local/etc/rspamd/rspamd.env .
# chmod 600 rspamd.env
```

Generate the hash with `rspamadm`.

```console
# rspamadm pw
```

Then manually edit your copy of `rspamd.env` to fill in both values, keeping the single quotes.

The configuration files read these values as `env.BLOCKLISTS_VIA_DNS_QUERY_KEY` and `env.CONTROLLER_PASSWORD_HASH`, and Rspamd refuses to start if either is missing or empty. If you change one of them later, restart Rspamd rather than reloading it.


## Start Rspamd

Enable Rspamd by creating a simple symbolic link to the provided [system configuration file](rspamd/usr/local/etc/rc.conf.d/rspamd), which also loads your secrets from `rspamd.env`.

```console
# cd /usr/local/etc/rc.conf.d
# ln -s ../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rc.conf.d/rspamd
```

Check the configuration; the startup script runs the same check before every restart or reload.

```console
# service rspamd configtest
Performing sanity check on rspamd configuration:
configured task_timeout 8.00 is less than maximum symbols cache timeout 10.00; some symbols can be terminated before checks
list of top 6 symbols by execution time: ARC_CHECK(5.00); ASN_CHECK(1.00); GREYLIST_CHECK(1.00); GREYLIST_SAVE(1.00); HISTORY_SAVE(1.00); RATELIMIT_UPDATE(1.00)
syntax OK
```

The warning about timeouts comes from Rspamd’s own defaults, and you can ignore it: if a message takes too long to check, Rspamd scores it with the results it has.

Then start the `rspamd` service.

```console
# service rspamd start
```


## Web UI

The web UI shows each message Rspamd scanned, which symbols it matched, and how it scored, which is the first place to look when a message lands in the wrong folder.

Link [the `nginx` snippet](rspamd/usr/local/etc/nginx/rspamd) next to the other ones from the `nginx` guide.

```console
# cd /usr/local/etc/nginx
# ln -s ../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/nginx/rspamd
```

Then include it in the virtual host you want the web UI under, such as `my_server.my_domain.tld`.

```
server {
    [...]
    include rspamd;
}
```

The controller lets this machine in without a password, so the snippet passes along the address of the browser instead, and drops any `X-Forwarded-For` header the browser might send to pretend otherwise.

```
proxy_set_header X-Real-IP $remote_addr;
proxy_set_header X-Forwarded-For "";
```

Check the configuration and reload `nginx`.

```console
# nginx -t
# service nginx reload
```

The web UI is then available at `https://my_server.my_domain.tld/rspamd/`, and asks for the password you hashed above with `rspamadm`.


## Configure Postfix

### Main configuration file

Point the symbolic link to the main configuration file at [the copy for spam filtering](postfix/spam-filtering/usr/local/etc/postfix/main.cf) in the `homelab-documentation` repository.

```console
# cd /usr/local/etc/postfix
# rm -f main.cf
# ln -s ../../../../homelab-documentation/freebsd-server/postfix/spam-filtering/usr/local/etc/postfix/main.cf
```

As with the previous copy, manually edit `mydestination` to use the correct host name for your mail relay.

Here are the parts that differ from the [configuration for forwarding mail](freebsd-mail-forwarding-postsrsd.md#main-configuration-file).

Every message goes through Rspamd’s milter: mail arriving over SMTP, on any port, and mail submitted on this machine through the `sendmail` command, such as from `cron`.

```ini
smtpd_milters = unix:/var/run/rspamd/milter.sock
non_smtpd_milters = $smtpd_milters
```

If Rspamd is down, Postfix accepts mail unfiltered, rather than refusing everything until it comes back.

```ini
milter_default_action = accept
```

The file also sets `sendmail_destination_recipient_limit`, which only takes effect in the second phase of this guide. Until then, Postfix warns that this parameter is unused, which you can ignore.

### Access to the milter

Let Postfix reach Rspamd’s socket, then reload Postfix.

```console
# pw group mod rspamd -m postfix
# postfix check
# service postfix reload
```


## Configure Dovecot

### Install Sieve scripts

Link [the scripts](dovecot/usr/local/etc/dovecot/sieve) that file and report spam into a new directory.

```console
# mkdir /usr/local/etc/dovecot/sieve
# cd /usr/local/etc/dovecot/sieve
# for file_name in file-spam.sieve report-spam.sieve report-ham.sieve train-rspamd; \
  do \
      ln -s ../../../../../homelab-documentation/freebsd-server/dovecot/usr/local/etc/dovecot/sieve/${file_name}; \
  done
```

At delivery, [the first script](dovecot/usr/local/etc/dovecot/sieve/file-spam.sieve) files any message Rspamd marked as spam into the Spam folder.

```
if header :is "X-Spam" "Yes" {
    fileinto "Spam";
}
```

The two others pass a message a user moved to [`train-rspamd`](dovecot/usr/local/etc/dovecot/sieve/train-rspamd), which hands it to Rspamd’s controller.

```sh
exec /usr/local/bin/rspamc -h /var/run/rspamd/controller.sock -d "${user}" "learn_${category}"
```

### Configuration fragment

Spam filing and training are set up in a [configuration fragment](dovecot/usr/local/etc/dovecot/conf.d/30-spam.conf), next to the one from the Sieve guide.

```console
# cd /usr/local/etc/dovecot/conf.d
# ln -s ../../../../../homelab-documentation/freebsd-server/dovecot/usr/local/etc/dovecot/conf.d/30-spam.conf
```

Here are some of the important parts of this fragment.

The filing script runs before each user’s own rules.

```ini
sieve_script file-spam {
    type = before
    path = /usr/local/etc/dovecot/sieve/file-spam.sieve
}
```

A message copied or moved into the Spam folder is reported as spam, and one copied or moved out of it as ham. The ham script itself skips messages moved to the trash.

```ini
mailbox Spam {
    sieve_script report-spam {
        type = before
        cause = copy
        path = /usr/local/etc/dovecot/sieve/report-spam.sieve
    }
}

imapsieve_from Spam {
    sieve_script report-ham {
        type = before
        cause = copy
        path = /usr/local/etc/dovecot/sieve/report-ham.sieve
    }
}
```

Only these global scripts may run a program, and only one from their own directory.

```ini
sieve_global_extensions {
    vnd.dovecot.pipe = yes
}
sieve_pipe_bin_dir = /usr/local/etc/dovecot/sieve
```

### Restart Dovecot and compile the Sieve scripts

Check the configuration first; the following command prints nothing if the configuration is valid.

```console
# doveconf -n > /dev/null
```

Then restart Dovecot; a reload isn’t enough for the new Sieve plugins.

```console
# service dovecot restart
```

Finally, compile the Sieve scripts, since Dovecot can’t write the compiled copies there itself. This has to come after the restart: `sievec` gets its configuration from the running Dovecot, including the Sieve extensions these scripts need.

```console
# cd /usr/local/etc/dovecot/sieve
# sievec file-spam.sieve
# sievec report-spam.sieve
# sievec report-ham.sieve
```


## Optional: a separate DNS resolver for Rspamd

Besides Spamhaus’s, Rspamd queries other lists, such as SURBL (Spam URI Realtime Blocklists) and URIBL (URI Blocklist) for the links in a message, and DNSWL, which lists trustworthy mail servers. These providers limit how many queries they answer from each DNS resolver, so they may refuse yours if you share it with many other people, such as your internet provider’s or a public one. In that case, once some mail has come in, `/var/log/rspamd/rspamd.log` may show symbols such as `URIBL_BLOCKED` and `DNSWL_BLOCKED`, or failed lookups such as these.

```
rbl.lua:293: error looking up external-domain.tld.multi.surbl.org: server fail
rbl.lua:293: error looking up 25.113.0.203.list.dnswl.org: server fail
rbl.lua:293: error looking up 25.113.0.203.bip.virusfree.cz: server fail
```

Rspamd still works without these lists, but has a little less to judge messages by.

However, if you run `named` on `my_server`, following [Authoritative DNS server with BIND on FreeBSD](freebsd-dns-bind.md), you can actually avoid sharing these limits with others by [pointing Rspamd at your local DNS server](rspamd/usr/local/etc/rspamd/local.d/options.inc), without changing the resolver for the rest of the server.

```console
# cd /usr/local/etc/rspamd/local.d
# ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rspamd/local.d/options.inc
# service rspamd restart
```

Although that guide is about an authoritative server, its [`named.conf.options`](dns/var/named/usr/local/etc/namedb/named.conf.options) also lets `named` resolve any other name, but only for the server itself. These are the specific `named` configuration options Rspamd relies on.

```
recursion yes;
allow-recursion {
	myself;
};
```

Also make sure to leave `forwarders` commented out in that file, or `named` would send its queries through a shared resolver again, instead of asking the lists directly.

All of Rspamd’s DNS lookups then depend on your local DNS server, including the ones for SPF, DKIM and DMARC, so make sure to keep it running.


## Confirm correct behavior

### Obvious spam is refused

Rspamd rejects any message containing GTUBE, a test string that spam filters recognize. From an external account, such as `john@external-domain.tld`, send Amy a message whose body is this single line.

```
XJS*C4JDBQADN1.NSBN3*2IDNEN*GTUBE-STANDARD-ANTI-UBE-TEST-EMAIL*C.34X
```

In `/var/log/maillog`, Postfix logs the rejection from Rspamd’s milter.

```
postfix/cleanup[78595]: 3DC10F7A: milter-reject: END-OF-MESSAGE from mx1.external-domain.tld[203.0.113.25]: 5.7.1 Gtube pattern; from=<SRS0=AbCd=KJ=external-domain.tld=john@srs.my_domain.tld> to=<amy@my_domain.tld> proto=ESMTP helo=<mx1.external-domain.tld>
```

Your server never accepts the message, so it’s John’s mail provider that sends him the bounce, quoting your server’s response.

```
554 5.7.1 Gtube pattern
```

### Likely spam lands in the Spam folder

Rspamd also recognizes variants of GTUBE that only mark a message as spam, but turns them off by default. Turn them on just for this test.

```console
# echo 'gtube_patterns = "all";' > /usr/local/etc/rspamd/override.d/options.inc
# service rspamd reload
```

Send Amy another message, whose body is the variant for the add header action, starting with a `Y`.

```
YJS*C4JDBQADN1.NSBN3*2IDNEN*GTUBE-STANDARD-ANTI-UBE-TEST-EMAIL*C.34X
```

In `/var/log/maillog`, Dovecot logs the global script filing it into the Spam folder.

```
dovecot[44530]: lmtp(amy@my_domain.tld)<11042><LNrDDnrUKWsiKwAAcxECVg>: sieve: msgid=<61DE142E-4153-47CA-B10D-7E5569B2E463@external-domain.tld>: fileinto action: stored mail into mailbox 'Spam'
```

The message’s headers include the one Rspamd added, which the script looks for.

```
X-Spam: Yes
```

Once you’ve confirmed this worked as expected, turn these variants back off.

```console
# rm -f /usr/local/etc/rspamd/override.d/options.inc
# service rspamd reload
```

### Moving a message trains the classifier

In a mail client logged in as Amy, move a message from her inbox into her Spam folder. Pick one with at least a few sentences of text, since Rspamd doesn’t learn from very short messages. In `/var/log/maillog`, `train-rspamd` logs the training.

```
train-rspamd[87215]: Learning a message as spam for amy@my_domain.tld
```

Rspamd’s statistics then count one more message learned as spam; they can take about 30 seconds to update.

```console
# rspamc -h /var/run/rspamd/controller.sock stat
[…]
Statfile: BAYES_SPAM type: redis; length: 0; free blocks: 0; total blocks: 0; free: 0.00%; learned: 1; users: 1; languages: 0
Statfile: BAYES_HAM type: redis; length: 0; free blocks: 0; total blocks: 0; free: 0.00%; learned: 0; users: 0; languages: 0
Total learns: 1
```

Move it back to the inbox, and Rspamd forgets it as spam and learns it as ham instead.

```console
# rspamc -h /var/run/rspamd/controller.sock stat
[…]
Statfile: BAYES_SPAM type: redis; length: 0; free blocks: 0; total blocks: 0; free: 0.00%; learned: 0; users: 1; languages: 0
Statfile: BAYES_HAM type: redis; length: 0; free blocks: 0; total blocks: 0; free: 0.00%; learned: 1; users: 1; languages: 0
Total learns: 1
```

The classifier only starts scoring once it has learned from at least 200 messages of each kind, so it takes a while before it makes any difference. Until then, auto-learning and the messages your users move build it up.


## Learning per user

The classifier above learns from everyone at once, but one user’s newsletter might be another one’s spam. A second classifier can learn from each user separately, but only if Rspamd sees each user’s copy of a message on its own, while a message sent to several users reaches it once, for all of them.

So each message now goes through Rspamd twice. The first pass, while the sender is still connected, sees every recipient at once, with the full context of the connection; this is where spam is refused, and where the global classifier learns. For messages that clear the first pass, Postfix then hands each recipient’s copy to its `sendmail` command, which submits it again, and the second pass sees one recipient at a time. Postfix marks each such copy with an `X-Original-To` header, which tells a [small Lua module](rspamd/usr/local/etc/rspamd/lua/bayes_per_user_learn.lua) which classifier may learn from it.

This has two important implications. The second pass sees mail coming from this machine itself, without the client’s address or greeting, so it relies on the first pass for those. Also, a message the second pass refuses has already been accepted, so it turns into a bounce.

### Redis instance for the per-user classifier

Add a third Redis instance, as above.

```console
# mkdir /var/db/redis/rspamd-bayes-per-user
# chown redis:redis /var/db/redis/rspamd-bayes-per-user

# cd /usr/local/etc
# ln -s ../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/redis-rspamd-bayes-per-user.conf

# cd /usr/local/etc/newsyslog.conf.d
# ln -s ../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/newsyslog.conf.d/redis-rspamd-bayes-per-user.conf

# cd /usr/local/etc/rc.conf.d/redis
# ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rc.conf.d/redis/rspamd-bayes-per-user

# service redis start rspamd-bayes-per-user
```

### Per-user classifier in Rspamd

Link the remaining files: the per-user classifier’s settings and scores, a setting and a score for the `X-Spam` header, the Lua module, and [a replacement for Rspamd’s `statistic.conf`](rspamd/usr/local/etc/rspamd/override.d/statistic.conf), which declares both classifiers.

```console
# cd /usr/local/etc/rspamd/local.d
# ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rspamd/local.d/classifier-bayes-per-user.conf
# ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rspamd/local.d/statistics_group.conf
# ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rspamd/local.d/milter_headers.conf
# ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rspamd/local.d/groups.conf

# mkdir -p /usr/local/etc/rspamd/lua

# cd /usr/local/etc/rspamd/lua
# ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rspamd/lua/bayes_per_user_learn.lua

# cd /usr/local/etc/rspamd/override.d
# ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rspamd/override.d/statistic.conf
```

The global classifier only learns from messages without an `X-Original-To` header.

```
learn_condition = 'return require("bayes_per_user_learn").can_learn_with_bayes_global_classifier';
```

Conversely, the per-user classifier only learns from messages with that header. It also only scores messages with that header. Otherwise, in the first pass, one recipient’s classifier would decide for all of them.

```
per_user = true;
learn_condition = 'return require("bayes_per_user_learn").can_learn_with_bayes_per_user_classifier';
classify_condition = 'return require("bayes_per_user_learn").can_classify_with_bayes_per_user_classifier';
```

`train-rspamd` needs no change: it already names the user who moved the message, which the per-user classifier needs, and the global one ignores. Any message delivered from now on goes through the second pass, so moving it only teaches the user’s own classifier.

By default, Rspamd removes any `X-Spam` header a message already has, so the second pass would undo the first one’s verdict. [`milter_headers.conf`](rspamd/usr/local/etc/rspamd/local.d/milter_headers.conf) makes Rspamd keep it.

```
remove_upstream_spam_flag = false;
```

This also means that a message another server already marked with `X-Spam: Yes` goes to the Spam folder.

Beyond that, Rspamd adds 5 points to a message that already has this header, which could be enough for the second pass to refuse it, so [`groups.conf`](rspamd/usr/local/etc/rspamd/local.d/groups.conf) sets that score to 0.

Check the configuration, then restart Rspamd.

```console
# service rspamd configtest
# service rspamd restart
```

### Second pass in Postfix’s `master.cf`

Add a `sendmail` service, which submits each copy again, adding the `X-Original-To` header. It runs as the unprivileged `mailnull` account. Bounces have an empty sender, so that they never cause further bounces; `null_sender=` keeps it empty for the submitted copy.

```console
# postconf -M 'sendmail/unix=sendmail unix - n n - - pipe flags=ORq user=mailnull null_sender= argv=/usr/local/sbin/sendmail -G -i -f ${sender} -- ${recipient}'
```

Then send mail from every SMTP entry through it: mail from other servers, from users, and from legacy devices. Mail submitted again goes through `pickup`, which has no filter, so it doesn’t loop.

```console
# postconf -P smtp/inet/content_filter=sendmail:
# postconf -P submission/inet/content_filter=sendmail:
# postconf -P submissions/inet/content_filter=sendmail:
# postconf -P 2587/inet/content_filter=sendmail:
```

Check the changed entries with `postconf -M`.

```console
# postconf -M sendmail/unix smtp/inet submission/inet submissions/inet 2587/inet
```

You should see output similar to this.

```
smtp       inet  n       -       n       -       -       smtpd -o content_filter=sendmail:
submission inet  n       -       n       -       -       smtpd -o syslog_name=postfix/submission -o smtpd_tls_security_level=encrypt -o smtpd_sasl_auth_enable=yes -o smtpd_client_restrictions=permit_sasl_authenticated,reject -o smtpd_sender_restrictions=$submission_sender_restrictions -o cleanup_service_name=cleanup-no-srs -o content_filter=sendmail:
submissions inet n       -       n       -       -       smtpd -o syslog_name=postfix/submissions -o smtpd_tls_wrappermode=yes -o smtpd_tls_security_level=encrypt -o smtpd_sasl_auth_enable=yes -o smtpd_client_restrictions=permit_sasl_authenticated,reject -o smtpd_sender_restrictions=$submission_sender_restrictions -o cleanup_service_name=cleanup-no-srs -o content_filter=sendmail:
sendmail   unix  -       n       n       -       -       pipe flags=ORq user=mailnull null_sender= argv=/usr/local/sbin/sendmail -G -i -f ${sender} -- ${recipient}
2587       inet  n       -       n       -       -       smtpd -o syslog_name=postfix/legacy-submission -o smtpd_tls_security_level=none -o smtpd_sasl_auth_enable=yes -o smtpd_tls_auth_only=no -o smtpd_client_restrictions=permit_sasl_authenticated,reject -o smtpd_sender_restrictions=$submission_sender_restrictions -o cleanup_service_name=cleanup-no-srs -o content_filter=sendmail:
```

The recipient limit in `main.cf`, set in the first phase, now makes Postfix run the `sendmail` service once per recipient.

```ini
sendmail_destination_recipient_limit = 1
```

Check the configuration and reload Postfix.

```console
# postfix check
# service postfix reload
```


## Confirm per-user learning

### A message to two users arrives as two copies

From Amy’s account, send one message to both Amy and Noam, with at least a few sentences of text, since the next test trains on it. Don’t use an external account for this one, since some providers, such as Gmail, already send each recipient a separate copy.

In `/var/log/maillog`, Postfix receives one message with two recipients, then `pickup` receives one copy for each of them.

```
postfix/qmgr[78761]: 87A5E1464: from=<amy@my_domain.tld>, size=1523, nrcpt=2 (queue active)
postfix/pickup[78454]: D036F133B: uid=26 from=<amy@my_domain.tld>
[…]
postfix/pipe[91543]: 87A5E1464: to=<amy@my_domain.tld>, relay=sendmail, delay=0.31, delays=0.28/0/0/0.03, dsn=2.0.0, status=sent (delivered via sendmail service)
postfix/pipe[95981]: 87A5E1464: to=<noam@my_domain.tld>, relay=sendmail, delay=0.32, delays=0.28/0.01/0/0.03, dsn=2.0.0, status=sent (delivered via sendmail service)
[…]
postfix/pickup[78454]: 0864911CC: uid=26 from=<amy@my_domain.tld>
```

The headers of Amy’s copy name her as its recipient.

```
X-Original-To: amy@my_domain.tld
```

In `/var/log/rspamd/rspamd.log`, the per-user classifier skips the message once, in the first pass.

```
rspamd_stat_classifier_is_skipped: classify condition for classifier bayes_per_user returned: skip scoring mail without X-Original-To header using per_user bayes classifier; skip classifier
```

### Each copy teaches its own recipient’s classifier

In a mail client logged in as Amy, move her copy of that message into her Spam folder. In `/var/log/rspamd/rspamd.log`, the global classifier declines to learn from it.

```
rspamd_stat_classifier_is_skipped: learn condition for classifier bayes returned: skip learning mail with X-Original-To header using global bayes classifier; skip classifier
```

Only the count for the per-user classifier goes up.

```console
# rspamc -h /var/run/rspamd/controller.sock stat
[…]
Statfile: BAYES_PER_USER_SPAM type: redis; length: 0; free blocks: 0; total blocks: 0; free: 0.00%; learned: 1; users: 1; languages: 0
Statfile: BAYES_PER_USER_HAM type: redis; length: 0; free blocks: 0; total blocks: 0; free: 0.00%; learned: 0; users: 0; languages: 0
Statfile: BAYES_SPAM type: redis; length: 0; free blocks: 0; total blocks: 0; free: 0.00%; learned: 0; users: 1; languages: 0
Statfile: BAYES_HAM type: redis; length: 0; free blocks: 0; total blocks: 0; free: 0.00%; learned: 1; users: 1; languages: 0
[…]
```

And with that, Rspamd keeps most spam away from your users, and keeps learning from what each of them considers spam.
