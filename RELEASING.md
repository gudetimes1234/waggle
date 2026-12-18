# Releasing waggle

How to publish a version to Hex, using 0.3.0 as the example. Run every
command from the repository root.

## 1. Check

```sh
gleam format --check src test examples
prlimit --core=1:1 -- gleam test
(cd examples/todo_daemon && prlimit --core=1:1 -- gleam test)
gleam docs build
gleam export package-interface --out build/package-interface.json
gleam export hex-tarball
tar -xOf build/waggle-0.3.0.tar contents.tar.gz | tar -tz
```

- `gleam docs build` prints no warnings. Open
  `build/dev/docs/waggle/index.html` and click through the guides.
- The tarball lists `LICENSE`, `README.md`, `gleam.toml`, `include/` and
  `src/`, and nothing from `build/`, `test/`, `docs/` or `examples/`. Gleam
  doesn't put `CHANGELOG.md` in the tarball; it is published as the
  Changelog page of the docs instead.
- The version in `gleam.toml` and the top heading of `CHANGELOG.md` are the
  version you publish.

## 2. Merge

The release is cut from `main`:

```sh
git switch main
git merge --ff-only v0.3
```

## 3. Publish

```sh
gleam publish
```

It asks for your Hex credentials (or uses `HEXPM_API_KEY`), shows the files
and asks you to confirm, then publishes the package and its docs to
hexdocs.pm.

## 4. Tag and push

The docs link every function to its source at the tag `v0.3.0`, so push the
tag right after publishing:

```sh
git tag -a v0.3.0 -m "waggle 0.3.0"
git push origin main v0.3.0
```

## 5. After

- Check https://hex.pm/packages/waggle and https://hexdocs.pm/waggle/.
- Start the next version's section at the top of `CHANGELOG.md`.
