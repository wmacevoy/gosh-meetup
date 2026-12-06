# gosh-meetup

A [gosh](https://github.com/wmacevoy/gosh) meetup server of your own on AWS, the waker that starts
it without an AWS login, and the doctor that checks both. It is separate from gosh, so getting it
does not mean cloning all of gosh.

The meetup is one `t4g.nano` that stops itself after an idle hour. It costs about $0.08 a month
stopped (its 1 GB disk), and about $0.01 an hour while running, IPv4 address included.

## What you need

- An AWS account of your own, and the AWS CLI signed in to it under a profile
  (`aws configure sso`, or `aws login`).
- gosh on your machine (`gosh --version`).
- An ssh key, `~/.ssh/id_ed25519.pub` (or `MEETUP_SSH_PUB`).
- The server's host key is ed25519 unless `MEETUP_HOSTKEY=rsa` (RSA-4096), for those who would
  rather not rest the meetup's identity on an elliptic curve. The key gives the address, so the
  choice is made once, before `key`.
- `bash`, `python3`, `curl`, `dig`.

## Quick start

```sh
git clone git@github.com:wmacevoy/gosh-meetup
cd gosh-meetup/aws
P=myprofile                       # your AWS CLI profile
bin/meetup $P key                 # the server's host key, in ~/.config/gosh-cloud/$P
bin/meetup $P up                  # the network and the server (it asks first)
bin/meetup $P install             # gosh-server, the meetup service, the idle stop
bin/meetup $P wake-setup          # the waker: start it later without an AWS login
./meetup-doctor.sh $P             # check all of it
```

Then, once, at the top of `~/.ssh/config`:

```
Include ~/.config/gosh-cloud/*/ssh_config
```

After that, `ssh gosh-meetup` and `gosh --meetup=gosh-meetup HOST` work. Before using it after an
idle hour, run `bin/meetup $P touch`. It starts the server through the waker, if the server is
stopped, and points the ssh config at the address it answers on.

## Keep the state directory safe

`~/.config/gosh-cloud/<profile>` (or `MEETUP_STATE`) holds:

- the server's host key, which is its identity and its IPv6 address;
- the waker's secret;
- the address it last answered on.

Back it up somewhere private, and never put it in a repository. `bin/meetup key` refuses a
repository that git-crypt does not encrypt.

## The waker

The waker is a Lambda function behind a URL, with a secret header. Its role may start this one
server and write its DNS records, if it has a name, and nothing else. Its credentials are useless
outside the function. `bin/meetup $P wake-check` asks AWS whether all of that is so, and the
doctor runs it.

A server made again by `up` gets a new id: run `wake-setup` again. The doctor says "id drift"
until you do.

## Layout

| Path | What it is |
|---|---|
| `aws/bin/meetup` | All the commands. Its header documents them, and the settings (`MEETUP_*`). |
| `aws/meetup/wake.py` | The waker's code. |
| `aws/meetup-doctor.sh` | The doctor. `MEETUP_DOCTOR_MORE` adds checks of your own. |

A server with no way in, which reaches the meetup through a reverse tunnel
(`bin/meetup $P jump`), is to come in `hetzner/`.

## License

MIT; see `LICENSE`. gosh itself is GPL-3.
