# QuickTarget

Track mobs by name, then find, mark and tag them with one keybind. Useful for hunting rare spawns, quest mobs and anything else you're farming in a crowd.

Made for **WoW Forever** (interface `16001`).

## Features

- **Track by name**: target an enemy and type `/qtarget`, or type `/qtarget <name>`. Tracked mobs are listed in a small, movable tracker window.
- **One-key find**: press the keybind to target a tracked mob nearby. QuickTarget then puts a raid icon on it (skull by default) and casts your tag spell on it.
- **Tag spell per class**: picks a sensible default, such as Hunter's Mark, Faerie Fire, Shadow Word: Pain, Fire Blast or Charge. You can change the spell and its rank in the options. Caster spells default to Rank 1 to save mana.
- **Quest targets**:
  - **Quest log:** a **Track this quest** button on the quest details panel adds the mobs that quest needs.
  - **Quest tracker:** a Hunter's Mark button on each quest does the same. It works with EllesmereUI's tracker, Blizzard's (also when ElvUI skins it) and Questie's.
  - **Cleanup:** quest mobs leave the list by themselves once their objective is done or the quest leaves your log.
- **Click to target**: click a row in the tracker to target that mob.
- **Minimap button**:
  - **Click:** show or hide the tracker.
  - **Shift-click:** track your target.
  - **Right-click:** open the options.

## Install

1. Download the latest release, or this repository as a ZIP.
2. Put the folder in `World of Warcraft\_forever_\Interface\AddOns\`. The folder must be named exactly `QuickTarget`.
3. Restart the game, or `/reload` if it was already running.

## Setting up the keybind

Blizzard only lets addons target a mob from a keybind or a macro click. Either:

- **Keybind:** bind **Find tracked mob** under *Key Bindings → AddOns → QuickTarget*, or
- **Macro:** make one containing `/click QuickTargetFind`. Capital Q, T and F matter.

If you'd rather drag a macro onto your bars, `/qtarget macro` creates a `QuickTarget` macro and keeps it up to date.

## Commands

| Command | What it does |
|---|---|
| `/qtarget` | Track your current target |
| `/qtarget <name>` | Track a mob by name |
| `/qtarget show` / `hide` | Show or hide the tracker |
| `/qtarget clear` | Stop tracking everything |
| `/qtarget options` | Open the options (tag spell, rank, raid icon) |
| `/qtarget minimap` | Show or hide the minimap button |
| `/qtarget macro` | Turn the managed `QuickTarget` macro on or off |
| `/qtarget help` | List the commands |

## Optional addons

- **QuestieDB**: much better quest targets. It knows a quest's kill objectives and, for collect objectives, the mobs most likely to drop the item. Without it, QuickTarget falls back to reading the objective text, for example "Kobold Vermin slain: 0/8".
- **EllesmereUI Quest Tracker**: gets the Hunter's Mark button on each quest.

## Good to know

- Macros can't change in combat. If you add or remove mobs mid-fight, the find keybind updates as soon as combat ends.
- The find macro holds about 20 names, and one quest adds at most 10 mobs.
- Targeting matches part of a name, as `/tar` does, so tracking "Defias" finds every Defias mob nearby.

## Issues

Found a bug or have an idea? Open an [issue](../../issues).

## AI disclosure

Much of this addon's code was written with the help of an AI coding assistant (Claude). It's tested in game and maintained by me, but it hasn't been audited line by line. Any destructive behavior (updating bars, buying things, etc.) is human audited prior to release. Please report anything that misbehaves.

## Credits

Bundles LibStub, CallbackHandler-1.0, LibDataBroker-1.1 and LibDBIcon-1.0, each under its own license.

World of Warcraft is a trademark of Blizzard Entertainment. This addon is not affiliated with or endorsed by Blizzard or the WoW Forever team.

## License

This addon's own code is released into the public domain under [The Unlicense](LICENSE): use it, copy it, change it, sell it, no attribution needed.

Not covered:
- Everything in `Libs/` keeps its original license (LibStub: public domain; CallbackHandler-1.0: BSD, see its `LICENSE.txt`; LibDataBroker-1.1 and LibDBIcon-1.0: their authors' terms).
