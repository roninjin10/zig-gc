# VibeLang Zig pilot for zig-gc

The [manifest](../vibelang-zig.json) describes one region on [the baseline](https://github.com/roninjin10/zig-gc/tree/ce820ab099a6a6a7801ad41208e16343386d85f2). Each declaration expands into the existing Zig at the specified lines. This is an opt-in experiment. The ordinary build still uses the tracked Zig directly.

The first declaration in [link.vzig](link.vzig) is `link module_definition_file`. Its layout and field checks come from the form in the manifest.

## Reproduce

Use Python 3.9+ and a checkout of [VibeLang Zig at 41eb0f7f](https://github.com/smithersai/vibelang-zig/tree/41eb0f7f1dfc2427eae6dc1be5583203c5cd0396). Access to the toolkit is required. Set `KIT` to that checkout and run these commands at the root of this project.

```sh
export PYTHONPATH="$KIT"
python3 -m vibelang_zig check vibelang-zig.json
python3 -m vibelang_zig recover vibelang-zig.json
python3 -m vibelang_zig render vibelang-zig.json src/Compilation.zig | cmp - src/Compilation.zig
(cd "$KIT" && npm ci --ignore-scripts)
python3 -m vibelang_zig measure vibelang-zig.json | node "$KIT/count.cjs"
```

## Evidence

- `src/Compilation.zig` passed Zig 0.17.1 `ast-check`.

Both forward and reverse passes reproduced the sampled code byte for byte. A repeat pass gave the same declarations. The checks cover syntax and generation. Run the normal project tests before switching a build to generated code.

| o200k_base tokens | Raw | Without source comments |
| --- | ---: | ---: |
| Original regions | 215 | 215 |
| Unique declaration files | 79 | 79 |
| Project manifest | 119 | 119 |

The authored input including the manifest uses **17 fewer tokens**. Counts use js-tiktoken 1.0.21. They exclude these notes, tooling, prompts and generated output. Checking both representations into this branch increases repository size.

## Checks and next test

- Forms with uniqueness checks — link.
- Reference checks — No cross-form links declared.

Exercise every forwarded linker option with a non-default value, and compare forwarded settings with the compiler options structure.

To roll back the experiment, remove `vibelang-zig.json` and this pilot directory. No project build changes are needed.
