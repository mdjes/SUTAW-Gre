# Contributing

1. Change files under `src/`, then run `python3 tools/build.py`. Commit `sutaw-gre.sh` together with the source.
2. Run `python3 -m unittest discover -s tests` and `shellcheck -S warning sutaw-gre.sh`.
3. Every text the panel shows is written in Persian in the code and needs an English entry in `src/web/en.json` (`{}` stands for a value). A test fails when one is missing.
4. Test network changes in the lab (as root, on a machine with the tunnel kernel modules):

```bash
tests/lab/lab.sh up
tests/lab/e2e.sh        # install, join, panel
tests/lab/types.sh      # every type
tests/lab/backhaul.sh   # needs the Backhaul binary (tools/build-backhaul.sh)
tests/lab/backpack.sh   # needs the BackPack binary in $BACKPACK (tools/build-backpack.sh)
tests/lab/live.sh       # changing one tunnel must not disturb another (short)
tests/lab/relay.sh      # lab.sh up first, before each of these
tests/lab/pool.sh
tests/lab/acl.sh
tests/lab/lab.sh down
```

A merge to `main` is a release: servers update from it.
