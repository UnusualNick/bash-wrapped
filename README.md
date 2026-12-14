# Bash Wrapped

[![Bash 4.4 or newer](https://img.shields.io/badge/Bash-4.4%2B-5fff87?style=flat-square&logo=gnubash&logoColor=white&labelColor=212121)](https://www.gnu.org/software/bash/)
[![History formats: Bash and fish](https://img.shields.io/badge/history-Bash_%2B_fish-87d7ff?style=flat-square&labelColor=212121)](#choose-your-history)
[![GitHub stars](https://img.shields.io/github/stars/UnusualNick/bash-wrapped?style=flat-square&logo=github&color=ffff87&labelColor=212121)](https://github.com/UnusualNick/bash-wrapped/stargazers)
[![GitHub contributors](https://img.shields.io/github/contributors/UnusualNick/bash-wrapped?style=flat-square&color=ff87ff&labelColor=212121)](#contributors)
[![WTFPL v2](https://img.shields.io/badge/license-WTFPL_v2-5fff87?style=flat-square&labelColor=212121)](LICENSE)

What do you usually run right after `cd`? How many times did you check `git status`? Bash Wrapped turns your saved Bash or fish history into a Spotify Wrapped–style recap in your terminal.

<p align="center">
  <img src="docs/cover.png" width="720" alt="Bash Wrapped demo cover with green curly braces around BASH above pink WRAPPED lettering">
</p>

## Try it

You only need [one script](bash-wrapped.sh) and **Bash 4.4 or newer**. For the interactive view, use a UTF-8 terminal at least 40 columns wide and 20 rows tall.

```bash
git clone https://github.com/UnusualNick/bash-wrapped.git
cd bash-wrapped
./bash-wrapped.sh --demo   # sample data, no access to your history
./bash-wrapped.sh          # your saved history
```

Press **Space** or **Enter** to advance, **← / →** or **h / l** to browse, and **q** to quit. **1–9** jump to a card and **0** skips to the finale.

### Run without cloning

```bash
curl -fsSL https://raw.githubusercontent.com/UnusualNick/bash-wrapped/main/bash-wrapped.sh | bash
```

For the sample recap, replace `| bash` with `| bash -s -- --demo`. The interactive view reads keys from your terminal. Redirect the output for a plain text report.

This runs the current version on `main` with your user permissions. To review it first, download [the script](bash-wrapped.sh), read it, then run that same copy with `bash bash-wrapped.sh`.

<details>
<summary>Peek at two demo cards</summary>

| Your top five | Your busiest hour |
| :---: | :---: |
| ![Command chart led by git, followed by cd, nvim, npm and ls](docs/top-five.png) | ![Hourly activity graph with a peak at 19:00 local time](docs/activity.png) |

These screenshots use `--demo`. Your cards depend on what’s in your history.

</details>

## Choose your history

```bash
./bash-wrapped.sh --file "$HISTFILE"   # use your current shell's history path
./bash-wrapped.sh --file ~/.local/share/fish/fish_history # fish history
./bash-wrapped.sh --year 2026          # timestamped entries in that local year
./bash-wrapped.sh --plain > recap.txt  # save a text report
```

By default, Bash Wrapped reads the exported `HISTFILE`, or uses fish's history under `${XDG_DATA_HOME:-~/.local/share}/fish/fish_history` when `SHELL` points to fish, and otherwise falls back to `~/.bash_history`. If you started fish from another shell or set a custom `fish_history` session name, pass its history path with `--file`; custom names are stored as `${XDG_DATA_HOME:-~/.local/share}/fish/<name>_history`. History format is detected from the first nonempty line. If recent commands are missing, run `history -a` in Bash or `history save` in fish before starting the recap. The year filter uses Bash's `#epoch` lines or fish timestamps and excludes undated entries.

Set `NO_MOTION=1` to freeze the cover waveform or `NO_COLOR=1` for monochrome. Piping or redirecting output automatically selects the plain report. Run `./bash-wrapped.sh --self-test` to check the analyzer with synthetic data.

## What gets counted?

Bash Wrapped reads history locally. It never executes, modifies or uploads your entries.

- `git status | less` adds two commands: `git` and `less`. In longer pipelines, counting stops at the fourth `|`, so at most four stages count. Quoted and escaped pipes don’t split a command.
- `sudo apt update` adds one command: `apt`. The use of `sudo` is tracked separately.
- A pipeline still counts as **one history entry** for the automation estimate. That estimate measures patterns, not who wrote the commands.

For Bash, the parser groups simple, complete here-documents. For fish, it reads the first line of each saved command and ignores path metadata. Both formats skip long standalone encoded fragments. Transitions follow counted commands in file order, even across sessions.

The report shows command names rather than full command lines. **Review it before sharing:** private script names can appear, and the parser can mistake lines from pasted or multiline input for commands.

## Contributors

Thanks to [@RenamQ](https://github.com/RenamQ) for adding [fish history support](https://github.com/UnusualNick/bash-wrapped/pull/1) in our first pull request!

## License

[WTFPL, version 2](LICENSE).
