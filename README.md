# osu! replay rendering

This is a fork of [ppy/osu](https://github.com/ppy/osu) that renders `.osr` replays to a video from the command line.

## Usage

```bash
./osu! --render --replay play.osr --beatmap map.osz --skin skin.osk --output render.mp4
```

```bash
./osu! --render -replay=replay.osr -osu=map.osz -record -out=/tmp/out
```

## Requirements

- ffmpeg on `PATH`.
- A display with OpenGL support. On a headless Linux server, run it under `xvfb-run -a -s "-screen 0 1920x1080x24" dotnet osu.dll --render ...`.

## Notes

- Renders use an isolated `osu-render` data directory, so your main game library stays untouched and input files are never modified.
- Exit code is `0` on success, `2` on bad arguments and `1` on render failure.