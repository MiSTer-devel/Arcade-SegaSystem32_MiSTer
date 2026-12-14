# Sega System 32 for MiSTer FPGA

An FPGA recreation of Sega's **System 32** arcade board for the
[MiSTer](https://mister-devel.github.io/MkDocs_MiSTer/) platform, built
around **Golden Axe: The Revenge of Death Adder** (1992). It also runs
**Spider-Man: The Videogame**, **Holosseum**, **Super Visual Football**,
**Arabian Fight**, **Burning Rival**, **Dark Edge**, **SegaSonic The
Hedgehog**, **Rad Mobile**, Capcom's **Slip Stream**, **Alien3: The
Gun**, **Rad Rally**, **F1 Super Lap**, **Dragon Ball Z: V.R. V.S.**,
**Jurassic Park**, **The J.League 1994**, **F1 Exhaust Note** and **Air
Rescue**, which use the same board.

This is not a software emulator. The core rebuilds the board chip by chip:
the NEC V60 main CPU, Sega's custom video and system chips, the Z80 sound
system and the protection module of Golden Axe and Arabian Fight, each running at its original
clock. (The protection modules of Burning Rival, Dark Edge, SegaSonic,
F1 Super Lap, Dragon Ball Z and The J.League have never been read out; see Accuracy.) The NEC V60 was written from scratch for this core; as far as we know
it is the first FPGA implementation of that CPU.

## Supported games

| MRA | MAME set |
| --- | --- |
| `Golden Axe - The Revenge of Death Adder.mra` | `ga2` |
| `Golden Axe - The Revenge of Death Adder (US).mra` | `ga2u` |
| `Golden Axe - The Revenge of Death Adder (Japan).mra` | `ga2j` |
| `Spider-Man - The Videogame.mra` | `spidman` |
| `Spider-Man - The Videogame (US).mra` | `spidmanu` |
| `Spider-Man - The Videogame (Japan).mra` | `spidmanj` |
| `Holosseum.mra` | `holo` |
| `Super Visual Football - European Sega Cup.mra` | `svf` |
| `Super Visual Football - European Sega Cup (Original).mra` | `svfo` |
| `Super Visual Soccer - Sega Cup (US).mra` | `svs` |
| `Arabian Fight.mra` | `arabfgt` |
| `Arabian Fight (US).mra` | `arabfgtu` |
| `Arabian Fight (Japan).mra` | `arabfgtj` |
| `Burning Rival.mra` | `brival` |
| `Burning Rival (Japan).mra` | `brivalj` |
| `Dark Edge.mra` | `darkedge` |
| `Dark Edge (Japan).mra` | `darkedgej` |
| `SegaSonic The Hedgehog.mra` | `sonic` |
| `SegaSonic The Hedgehog (Prototype).mra` | `sonicp` |
| `Rad Mobile.mra` | `radm` |
| `Rad Mobile (US).mra` | `radmu` |
| `Slip Stream.mra` | `slipstrm` |
| `Slip Stream (Hispanic).mra` | `slipstrmh` |
| `Alien3 - The Gun.mra` | `alien3` |
| `Alien3 - The Gun (US).mra` | `alien3u` |
| `Alien3 - The Gun (Japan).mra` | `alien3j` |
| `Rad Rally.mra` | `radr` |
| `Rad Rally (US).mra` | `radru` |
| `Rad Rally (Japan).mra` | `radrj` |
| `F1 Super Lap.mra` | `f1lap` |
| `F1 Super Lap (Unprotected).mra` | `f1lapt` |
| `F1 Super Lap (Japan).mra` | `f1lapj` |
| `Dragon Ball Z - V.R. V.S..mra` | `dbzvrvs` |
| `Jurassic Park.mra` | `jpark` |
| `Jurassic Park (Japan).mra` | `jparkj` |
| `Jurassic Park (Japan, Original).mra` | `jparkja` |
| `Jurassic Park (Japan, Conversion).mra` | `jparkjc` |
| `The J.League 1994.mra` | `jleague` |
| `The J.League 1994 (Original).mra` | `jleagueo` |
| `F1 Exhaust Note.mra` | `f1en` |
| `F1 Exhaust Note (US).mra` | `f1enu` |
| `F1 Exhaust Note (Japan).mra` | `f1enj` |
| `Air Rescue.mra` | `arescue` |
| `Air Rescue (US).mra` | `arescueu` |
| `Air Rescue (Japan).mra` | `arescuej` |

The regional and revision sets differ from their parent only in the program
ROMs (Super Visual Soccer also has its own sound program; the SegaSonic
prototype differs in every ROM but one). The US
sets are wired for Sega's dedicated four-player cabinet, which has its own
coin switches. Each MRA tells the core how its cabinet is wired (the US coin
wiring, Holosseum's mirrored monitor), so there is nothing to set by hand.

## Requirements

| Item | Requirement |
| --- | --- |
| Board | DE10-Nano |
| SDRAM | **Required**: a 32 MB module or larger. The tile and sprite graphics are read from it while the game runs. |
| ROMs | MAME 0.288 zips, supplied by you; none are included here |

## Installing

update_all installs the core for you. To install by hand:

1. Copy `releases/Arcade-S32_YYYYMMDD.rbf` to `_Arcade/cores/` on the SD card.
   update_all installs it as `S32_YYYYMMDD.rbf`; either name loads.
2. Copy the `.mra` files in `releases/` to `_Arcade/`, and the folders in
   `releases/_alternatives/` to `_Arcade/_alternatives/`.
3. Put the ROM zips in `games/mame/`: `ga2.zip` (plus `ga2u.zip` or
   `ga2j.zip` for the regional sets), `spidman.zip` (plus `spidmanu.zip` or
   `spidmanj.zip`), `holo.zip`, `svf.zip` (plus `svfo.zip` or
   `svs.zip`), `arabfgt.zip` (plus `arabfgtu.zip` or `arabfgtj.zip`),
   `brival.zip` (plus `brivalj.zip`), `darkedge.zip` (plus
   `darkedgej.zip`), `sonic.zip` (plus `sonicp.zip`), `radm.zip`
   (plus `radmu.zip`), `slipstrm.zip` (plus `slipstrmh.zip`),
   `alien3.zip` (plus `alien3u.zip` or `alien3j.zip`), `radr.zip`
   (plus `radru.zip` or `radrj.zip`), `f1lap.zip` (plus `f1lapt.zip`
   or `f1lapj.zip`), `dbzvrvs.zip`, `jpark.zip` (plus `jparkj.zip`,
   `jparkja.zip` or `jparkjc.zip`), `jleague.zip` or `jleagueo.zip`,
   `f1en.zip` (plus `f1enu.zip` or `f1enj.zip`) and `arescue.zip` (plus
   `arescueu.zip` or `arescuej.zip`).
   Split and merged sets both work.

Loading a game takes about two seconds.

**Keep only one S32 core in `_Arcade/cores/`.** The MRAs ask for the core
as `S32`, and MiSTer loads whichever `S32_*.rbf` or `Arcade-S32_*.rbf` file
name sorts last. An older dated release left in that folder can load instead
of the new one, and any `S32_*` name sorts after every `Arcade-S32_*` name.
Quote the file name you are running in any bug report.

## Controls

Golden Axe, Spider-Man and Arabian Fight take up to four players, SegaSonic
three, Holosseum, Super Visual Football, Burning Rival and Dark Edge two,
and Rad Mobile one. Except in SegaSonic and Rad Mobile (below), each player
uses the D-pad or stick plus these
buttons. The MRAs map them to a pad by
default, and MiSTer's input mapping can change that:

| Button | Default pad button | Golden Axe | Spider-Man | Holosseum | Super Visual Football | Arabian Fight |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | A | Attack | Attack | Quick Tricks | Shoot | Attack |
| 2 | B | Jump | Jump | Fierce Tricks | Pass A | Jump |
| 3 | X | Magic | | | Pass B | |
| Start | Start | Start | Start | Start | Start | Start |
| Coin | R | Coin | Coin | Coin | Coin | Coin |
| Service | L | adds a service credit; moves the cursor in the service menu | same | same | same | same |
| Test | Select | opens the service menu; selects the highlighted item in it | same | same | same | same |

In Super Visual Football, Pass A and Pass B pass to the teammates marked A
and B on the pitch. The longer you hold a button, the harder the ball is
kicked.

**Burning Rival** uses six buttons per player, three punches and three
kicks, which the core adds as Buttons 4-6. Its MRA maps Light, Medium and
Heavy Punch to Y, X and L, Light, Medium and Heavy Kick to B, A and R, Start
to Start and Coin to Select. That uses every pad button, so Service and Test
have no default: map them in MiSTer's input menu, or use the OSD Service
option.

**Dark Edge** uses five buttons per player, named as on Sega's cabinet
stickers: Weak Punch, Strong Punch, Jump, Weak Kick and Strong Kick. Its
MRA maps the punches to Y and X, the kicks to B and A, Jump to R, Start to
Start and Coin to Select. As with Burning Rival, Service and Test have no
default.

**SegaSonic** is played with a trackball and one button, Spin Jump (the
game's own name for it). Player 1's ball is the mouse, or the left analog
stick of pad 1; players 2 and 3 use the left analog sticks of pads 2 and 3.
Each player's D-pad also rolls the ball (at MAME's speed for a digital
control, while the stick rests), and MiSTer spinners 1-3 roll players 1-3's
ball left and right, so a trackball or spinner that MiSTer reports as a
spinner works too. The ball counts every step as it arrives, as the real
board's counters do.
Spin Jump is A, Start is Start and Coin is Select; player 3's coin and start
are pad 3's. Service and Test have no default.

**Rad Mobile** is played with a steering wheel and two pedals, which the
board reads through an A/D converter. The wheel is the left analog stick of
pad 1 (left and right), or the D-pad, which turns it while held and lets it
return to the centre. The accelerator is A or the stick pushed up, the brake
B or the stick pulled down. A USB steering wheel works too: MiSTer sends its
wheel as the left stick, its accelerator pedal as the left stick pushed up
and its brake pedal as the right stick pushed up, and the core reads all
three. A stick or a pedal moved all the way is the pedal pressed fully.
The wheel the board reads turns no faster than a cabinet's wheel can,
about 0.17 s from the centre to full lock, whichever control steers. The
game ignores a wheel reading that jumps too far from the last one, so a
stick let go from full lock used to leave the car turning.
The cabinet's two buttons, Light and Wiper, are X and Y. Start is Start and
Coin is Select; Service and Test have no default. A game costs two credits.

**Slip Stream** uses the same wheel and pedals, read the same way, and a
two-position gear lever in place of Light and Wiper. Shift (X) throws the
lever: one press per change of gear, and it stays where it is thrown, as the
cabinet's does. Start is Start and Coin is Select; Service and Test have no
default. A game costs two credits. The game runs 416 pixels wide in its
menus and 320 wide in its races, and switches between them as it goes.

**Alien3: The Gun** is played with two mounted guns, whose aim the board
reads through the same A/D converter. Each player's left analog stick points
that player's gun, and a USB lightgun set to report its aim as an analog
stick does the same. The D-pad, and for player 1 a USB mouse, also move the
aim, which then stays where it is left, as a mounted gun does; the stick
takes the aim back as soon as it moves. The D-pad moves an axis only while
the stick's same axis is at rest, since MiSTer also presses the D-pad when
the stick is pushed. For a thumbstick, the OSD's Stick
aim option (shown for the gun games) makes the stick move the aim instead,
at a slow, medium or fast speed, and the aim stays where the stick is
released; Absolute, the default, is what a lightgun needs. The OSD's Stick
Y option reverses the stick's up and down (for a flight stick that reads
the other way round), in every Stick aim mode; the D-pad and the mouse
keep their direction. Fire (the trigger) is A and Bomb
(the gun's button) B; for player 1, the mouse's left button also fires and
its right button bombs, so a mouse, or a lightgun reporting as one, plays
on its own. Coin is Select. There are no start buttons: insert coins and pull a
trigger. Each player has a Service button (no default), and the game's
service mode has a GUN ADJUSTMENT screen that calibrates the guns.

**Rad Rally** uses Slip Stream's controls: the same wheel and pedals and
the same two-position gear lever, Shift (X). Start is Start and Coin is
Select; Service and Test have no default. The game's Transmission switch
is set to Manual. Rad Rally cabinets could be linked for multi-player
races; the core has no link board, which is a cabinet without the link
kit, and the game then runs as a single cabinet. Its course select is 416
pixels wide and its races 320.

**F1 Super Lap** uses Rad Mobile's wheel and pedals, read the same way.
The cabinet's two gear paddles and its Overtake button are Gear Up (R),
Gear Down (L) and Overtake (X); Start is Start and Coin is Select, and
Service and Test have no default. One credit starts a race. Like Rad
Rally, it was built to link cabinets; the core has no link board, and the
game runs as a single cabinet.

**Dragon Ball Z: V.R. V.S.** is a two-player fighting game on an 8-way
stick and three buttons, Punch L (A), Punch R (B) and Jump (X); Start is
Start and Coin is Select, and Service and Test have no default. Its board
is Rad Mobile's, with the A/D board fitted; the game reads three of its
channels every frame and never uses them, so nothing is connected there.

**Jurassic Park** is played with two mounted guns, read and aimed exactly
as Alien3's (left analog stick or a USB lightgun reporting as one; the
D-pad, and for player 1 a mouse; the same Stick aim and Stick Y options). Fire (the
trigger) is A, and for player 1 also the mouse's left button; Start is Start
and Coin is Select; Service and Test have no default. The cabinet's seat
moved on a motion drive board, which the core does not move; at every
power-on the game checks that board ("NET_WORK CHECKING NOW") for about
five seconds, and the core answers that check as the drive board does, so
the game then starts as on a real cabinet.

**The J.League 1994** is the Japanese edition of Super Visual Football, on
the same board with the same controls: Shoot (A), Pass A (B) and Pass B
(X), Start is Start and Coin is Select; Service and Test have no default.

**F1 Exhaust Note** uses Rad Mobile's wheel and pedals, read the same way,
with two gear buttons, Gear Up (R) and Gear Down (L); Start is Start and
Coin is Select, and Service and Test have no default. Its cabinet is a
twin, one board per seat, the two boards joined so that two players can
race each other. The core is one board: the left-hand seat, with its
partner switched off. The game waits a few seconds for the other seat,
then plays a one-player race; the twin's "READY FOR ENTRY" window for a
second player does not open.

**Air Rescue** is flown with a flight stick, pad 1's left stick or the
D-pad (which pushes the stick while held and lets it spring back to the
centre), and a throttle lever for height: pad 1's right stick up and down, or Throttle Up
(R) and Throttle Down (L), which move the lever and leave it where it is.
Shot (A) fires the gun and Missile (B) the missiles, the names the game's
own input test uses; Shot also starts the game, as the cabinet has no
start buttons. Coin is Select; Service and Test have no default. The
cabinet is a twin like F1 Exhaust Note's, and the core is again the
left-hand seat alone. The attract's title picture spans both seats'
monitors, so this seat shows its left half ("Air Re"), as on the real
cabinet's left-hand screen.

Service and Test are the cabinet's two service buttons. Like the real
buttons, they act when pressed, so they work at any time.

## OSD options

| Option | Default | What it does |
| --- | --- | --- |
| Aspect ratio | Original | the usual MiSTer setting |
| Scale | Normal | HDMI scaling: Normal, V-Integer, HV-Integer, Narrower HV-Integer |
| CRT Adjust | Off | a page of analog picture-geometry controls for a 15 kHz CRT (below) |
| Service | Off | switching it On opens the game's service menu |
| Reset | | resets the board |

**CRT Adjust** fits the analog picture to a CRT without touching the game:
the board's timing and sync rates stay native. Switch it On to show three
controls: **H-Size** (wider/narrower in 1.56% steps), **H-Position** and
**V-Shift**. Off is an exact bypass. The horizontal blanking of this raster
is short (80 of 400 dots), so the picture can move about 19 pixels right and
60 left at normal size; when H-Size enlarges the picture, move it left to
keep the right edge on screen. Positive V-Shift moves the picture up.
The engine is rmonic79's [MiSTer-CRT-Adjust](https://github.com/rmonic79/MiSTer-CRT-Adjust).

The OSD **Service** option opens the service menu; it is not the **Service**
button above, which moves the cursor once you are in it.

## Settings and high scores

Game settings (coinage, difficulty and so on) live in the board's EEPROM,
and the bookkeeping and high scores in its battery-backed sound RAM. The
core keeps both in one `.nvm` file in the `nvram` folder. **The file is
written each time you open the OSD**, and restored when the game is next
loaded. To go back to factory settings, delete the `.nvm` file.

To change settings, set the OSD **Service** option to On (or press Test):
the game's own service menu opens. Service moves the cursor and Test
selects; choose EXIT to return to the game. Switch the OSD option back to
Off before you use it again.

## The hardware

| Block | On the board | In the core |
| --- | --- | --- |
| Main CPU | NEC V60 at 16.10795 MHz | written from scratch, microcoded |
| Tilemaps | Sega 315-5387 (four scrolling layers, a text layer and a bitmap layer) | `rtl/video/` |
| Sprites | Sega 315-5386, drawing into a double frame buffer | `rtl/video/s32_sprite*.sv`; the frame buffers live in the DE10's DDR3 |
| Mixer and palette | Sega 315-5388 | `rtl/video/s32_mixer.sv` |
| Bus and interrupts | Sega 315-5385 | `rtl/sys32/` |
| Inputs | Sega 315-5296 I/O chip, plus an i8255 for players 3 and 4; SegaSonic's trackball board (three uPD4701A counters); Rad Mobile's A/D board (an OKI MSM6253 converter) | `rtl/sys32/` |
| Settings | 93C46 serial EEPROM | `rtl/sys32/eeprom_93c46.sv` |
| Sound | Z80, two YM3438 FM chips and an RF5C68-family PCM chip | `rtl/sound/` (FM by jt12, Z80 by tv80) |
| Protection (Golden Axe only) | NEC V25 running an encrypted program, talking to the V60 through an MB8421 dual-port RAM | `rtl/sys32/s32_v25.sv` |

In the 320-pixel mode the picture is 400 × 262 dots at a 6.25 MHz pixel
clock, 59.64 Hz. Burning Rival uses the board's 416-pixel mode: 512 × 262
dots at 8.053975 MHz, 60.04 Hz. SegaSonic shows its opening screens in that
mode and switches to 320 pixels for the game.

Every switch between the two widths changes the picture's width, line rate
and frame rate, as on the board. Slip Stream and Rad Rally switch many times
while they are played, between their menus and their races. With
`vsync_adjust=1` or `2` (or `vscale_mode=4` or `5`) in `MiSTer.ini`, the
MiSTer menu sets a new HDMI mode at each change, so the display re-syncs
and can go blank for a moment. Direct Video sends the core's own timing, so
there the display always re-syncs at a switch. With `vsync_adjust=0` and
the scaler, the HDMI output does not change.

## Accuracy

Reference authority, in order: the original Sega schematics, Charles
MacDonald's System 32 hardware notes, then current MAME as a behavioural
baseline. Where MAME and the hardware notes disagree, the core follows the
notes.

Every block was checked in simulation against MAME before it went into the
core: single-instruction CPU tests, whole-machine runs compared with MAME
instruction by instruction, the sound chips' register writes compared with
MAME's, and video frames compared pixel by pixel.

Things you may notice, or may want to know:

- **Stage-2 cave torches (Golden Axe).** The torches light the cave in a
  circle that grows, shrinks and flickers. MAME 0.288 does not draw this
  effect. The core uses the model that MAME added after 0.288
  (mamedev/mame#16038), so current MAME and the core agree.
- **CPU timing.** NEC never published a full cycle table for the V60, so
  its timing comes mostly from its bus and prefetch logic: every taken
  branch empties the prefetch queue and fetches its target again, as the
  data sheet describes, and the 16-byte queue is refilled four bytes at a
  time once four bytes are free, as NEC's 1986 paper on the V60's
  pipeline has it. NEC did publish clock counts for some
  instructions of the V70, the V60's sibling, which NEC described as
  identical inside with a different external bus. The core uses those V70
  figures, with this board's bus cycles in place of the V70's: 23 clocks
  for a multiply, 43 for a divide, 17 for an arithmetic shift, the delay
  from an interrupt to its handler, and the register-list (PUSHM, POPM),
  bit-field and task-switch instructions. They have not been measured on
  a V60. MAME charges a flat 8 clocks per instruction, so instruction
  timing can differ slightly from MAME.
- **CPU edge cases follow NEC's manual, not MAME.** A divide by zero takes
  the V60's Zero Divide exception, an overflowing extended divide (DIVX,
  DIVUX) sets the overflow flag and keeps its destination, and a software
  trap leaves interrupts enabled. An arithmetic shift left sets the
  overflow flag whenever the sign changes during the shift, and a shift or
  rotate count is a signed byte, so counts past the operand's width work
  as the manual describes. MAME does none of these. No game here is known
  to depend on them.
- **V60 instructions no game here uses.** The V60 has more instructions
  than these games run. Most of the rest are implemented from NEC's manual
  as well (bit-string logic, bit-field compare, decimal conversion, stack
  frames, test-and-set, the I/O port instructions and others). An opcode
  with no instruction, a privileged instruction outside execution level 0,
  an addressing mode the manual's tables rule out for an operand (an
  immediate destination, a register where an address is needed, an
  encoding with no mode assigned) and an operand value the manual
  refuses (an illegal level, a bit offset over 31, a bit field longer
  than 32 bits or running past its fourth byte, a privileged register
  number over 31) take the V60's own exceptions, as on the chip; MAME
  has none of those exceptions. The string instructions that use a fill
  or stop character and the downward bit searches are in as well; where
  the manual leaves a detail open (which way a pointer is left, how the
  flags read at a stop character) the choice made is recorded, and MAME
  differs from the manual on most of them. A downward string move of
  two different lengths takes each string from its own tail, as the
  manual says, where MAME moves the head elements; every such move the
  games make has equal lengths. Not implemented: floating point and the
  memory-management table instructions. The core stops if a program
  runs one.
  No game here is known to.
- **Interval timers** load and start on every write, a zero count included,
  as the hardware notes describe (MAME ignores a zero count). Only Air
  Rescue's power-on writes one.
- **Not drawn yet: the video mixer's gradation effect.** Burning Rival,
  Arabian Fight, Dark Edge and Slip Stream switch on a layer-edge
  smoothing ("gradation") effect in parts of their attract. The hardware
  notes describe it only in words, MAME ignores it too, and the core
  leaves those edges sharp rather than guess. The notes also say one
  mixer bit, which most games set, brightens the picture slightly. That
  is not applied either, because the amount is not known.
- **Solid tilemap backgrounds.** Colour 0 of a tile is normally
  see-through. A video register has one bit per scrolling layer that makes
  it solid instead; Dragon Ball Z's skies, Rad Rally's course select and
  Dark Edge's backgrounds are drawn that way. MAME does not draw it. The
  core makes colour 0 solid only in tiles that also carry a flag in their
  own tilemap entry, because every solid tile in those three games has it
  and SegaSonic, which sets the register bits during play with no flagged
  tile, shows no solid blocks on a real board. What that tile flag does on
  its own is not documented.
- **Palette writes in blend mode.** While a game has the video mixer's
  blend or gradation mode switched on, every colour it writes goes into
  both halves of the palette memory, as in MAME. SegaSonic tests for that
  before it builds the sky and trees of its opening chase, and a real
  board shows them; earlier releases of the core drew a black sky there.
  What the mixer chip does inside is not documented.
- **Wait states.** Games program the bus controller's wait-state table, one
  setting per megabyte of the main CPU's address space, and the core applies
  it as 3-, 4- or 5-clock bus cycles; MAME ignores the table. How many
  clocks each setting really adds is not documented, so those lengths are
  estimates checked against footage. The main CPU reaches the sound RAM by
  taking the Z80's bus, as on the board: each access waits until the Z80
  finishes its current machine cycle and stops (MAME skips this). The bus
  controller's own delay in that handover is not documented, so the core
  adds none. On the board the video chips can also stretch a main-CPU
  cycle, and the bus controller drives the Z80's wait line; the core
  models neither (nor does MAME), because when they act is not
  documented.
- **Sprite drawing speed.** The real sprite chip runs at 25 MHz, but its
  exact drawing rate is not documented. The core's sprite engine runs faster
  rather than risk dropping sprites, so a scene that would run out of time on
  a real board still completes here.
- **Video sync.** Line and frame lengths come from the board; the sync pulse
  position, width and polarity have not been measured on a real board.
- **Sound levels.** The core models the board's stereo line-out filter,
  taken from the schematic: the FM treble roll-off, and the PCM chip's
  bass cut and reconstruction filter. The schematic does not give the two
  DACs' output voltages, so the balance between FM and PCM was measured
  from a recording of a real board: PCM sits about 9 dB lower against FM
  than in MAME. A direct line-out recording would confirm the exact value.
- **FM channel clipping.** A YM3438 adds the operators of one channel in
  a nine-bit accumulator that saturates, so a voice with two or more loud
  carriers clips inside the chip. The core does the same (a change made
  to the jt12 FM core, in `jt12_acc.v`). Of the eighteen games' first two
  and a half minutes, only Jurassic Park drives a channel that hard.
- **FM tremolo, vibrato and envelopes.** More changes to jt12, all from
  the chip's traced logic. With its LFO switched off, a YM3438 holds the
  tremolo at full depth instead of none, and Holosseum plays one voice
  that way: it was about 6 dB too loud and too bright for eighteen
  seconds of one tune. And the LFO runs slightly faster than Yamaha's
  published table (1.4 % at the rate the games use), so vibrato was that
  much slow. And a note released while an SSG-EG envelope is in an
  inverted phase carries on from the level it had; it used to jump or
  be cut short, which clipped the end of the notes of one Spider-Man
  voice. Envelopes step on the chip's own timer grid, one level at a
  time, and no longer take a stray step when a note moves from attack
  to decay or is released (the FM sat about a tenth of a decibel low).
  The chip's phase generator, operator routing, feedback and frequency
  registers were checked sample for sample against the die-traced
  Nuked-OPN2 model, which found a channel's first operator keyed on a
  sample early (and two modulation paths a sample off with it), the
  envelope timer one state too long and, at the fastest envelope rates,
  the doubled steps on the wrong timer ticks; all are corrected.
  The FM output was then compared with MAME's FM model, voice by
  voice, on what each of the eighteen games writes to the chips in its
  first two and a half minutes: every voice's level agrees to within
  1 dB.
- **PCM resolution.** The PCM chip's output keeps all 16 bits, as Sega's
  documentation for this chip family describes (it drives the board's
  16-bit DAC directly). MAME treats it as a 10-bit part, so quiet or
  fading samples are smoother here than in MAME.
- **Super Visual Football** reaches its title screen about a second later
  than in MAME. Its power-on delay is a CPU timing loop (see CPU timing
  above), and MAME's flat 8 clocks per instruction runs it faster than the
  board's 16-bit bus can fetch it.
- **Holosseum** is viewed through a mirror in its cabinet, so the core shows
  the lines in reverse order. Still frames are exact; a change in the middle
  of a frame tears at a different screen line than on a real cabinet.
- **Arabian Fight's protection CPU** (a V25) passes data to the main CPU
  every frame through a dual-port RAM. The core runs it at the clock and
  wait states its program selects, from NEC's V25 manual; MAME models
  neither, so it is not a reference here. How the RAM's collision (`/BUSY`)
  and interrupt (`/INT`) pins are wired on the protection board is not
  known; like MAME, the core does not connect them.
- **Burning Rival's protection** is an FD1149 security module whose program
  has never been read out. The game sets a flag in work RAM, waits, and
  expects the module to have cleared it. The core models exactly that, as
  MAME does: those flag words read back as 0. Nothing else the game sends
  to the module affects play.
- **The 416-pixel mode** (Burning Rival) runs at the video chip's 8.05 MHz
  dot clock. Where the sync pulse sits in that mode, and on which line the
  board switches between widths, are not documented; the core switches once
  per frame, during vertical blanking. CRT Adjust applies to the 320-pixel
  mode only; a 416-pixel picture is passed through unchanged.
- **Dark Edge's protection** is also an FD1149 module whose program has
  never been read out. At the start of every vertical blank it writes to
  the game's work RAM, clearing two words the game waits on and counting
  down a timer; without those writes the game's screen stays black. The
  core makes the same writes at the same moment, as MAME does, between the
  main CPU's bus cycles.
- **SegaSonic's protection** (released version only) is a third FD1149
  module whose program has never been read out. When the game writes to one
  work-RAM address (at boot, at the start of a game and at each stage
  clear), the module sets the next stage number from a table in the program
  ROM and clears two words. The core does the same, as MAME does. The prototype has
  no module and does exactly those three things in its own program, which
  is the best evidence there is of what the module does. How soon after the
  write the module acts is not known; the core finishes before the main CPU's
  next bus cycle.
- **SegaSonic's trackball board.** How the board decodes its counter resets
  and the byte the game writes at `$C00074` is not documented; the core
  resets a counter on any write to it, as MAME does, and ignores
  `$C00074`.
- **F1 Super Lap's protection** (`f1lap` and `f1lapj`) is a fourth FD1149
  module whose program has never been read out. At the start of every
  vertical blank it clears one byte of the game's work RAM, and another if
  it holds $FF; MAME notes that a game cannot start without it. The core
  makes the same writes, as for Dark Edge. The factory-unprotected set
  (`f1lapt`) has no module, but its program is a different build rather
  than a patched copy, so it does not show what the module does.
- **Dragon Ball Z's protection** is a fifth FD1149 module whose program has
  never been read out. Once a frame the game writes a command to it and
  waits for a ready bit; the module then copies the game state the
  program has asked for into the word the program's main loop runs from,
  and without that copy the game never leaves its first, empty screen.
  The core does the copy as MAME does, as part of the command write, and
  always reads ready; how long the real module takes is not known.
- **Dragon Ball Z's settings.** The game reads its settings chip (a 93C46
  serial EEPROM) with an address one bit too long, so half of every read
  reaches the chip as an erase command followed by more clocks. A chip
  that carried those out would lose a third of the settings right after
  every save, and the game would find them damaged and start from its
  defaults at every power-on, which is what it does in MAME. The core's
  EEPROM drops a write or erase command that is followed by another clock
  before chip select falls: National's data sheets for the part tell the
  host to lower chip select before the next clock, and ROHM's sheet for a
  larger part of the family describes the cancel. ROHM's sheet for the
  closest relative of the board's own chip says the opposite, and the
  chip itself has not been measured, so this rests on the game: with the
  rule its settings survive a power cycle. No other game sends such a
  command.
- **F1 Exhaust Note's seat.** The twin cabinet's two boards share a small
  RAM on a bridge board, and a signal tells each board which seat it is.
  The core is the first seat with the bridge board fitted and nobody on
  the other side, the case the game's own code handles by giving up on
  its partner and playing alone. What sets that signal on a real cabinet,
  and what the shared RAM holds at power-on (the core fills it with $FF,
  as MAME does), are not known.
- **Air Rescue's seat and DSP board.** Air Rescue's twin cabinet is F1
  Exhaust Note's, but its boot waits for the other seat to answer a
  handshake on the shared RAM, and a single real board would wait there
  for ever. The core gives the answer the other board would give, and
  nothing else of it. The left-hand board also carries a DSP board, a NEC
  µPD77P25 with its own program, which the game asks to turn its state
  numbers into the offsets its program jumps through. That program has
  been read out, and the core runs it on a recreated µPD7725; how the DSP
  board connects it to the main CPU has not been traced, so that part is
  this project's reading of the two programs. MAME does not run this DSP
  and answers in its place.
- **The J.League's protection** is a sixth FD1149 module whose program has
  never been read out. The original release (`jleagueo`) hands two steps of
  its menus to it: moving from the mode menu to the team browser, and
  converting the team the player picks into the number the next screen
  uses, through a table. Without it the game stays on the mode menu. The later Rev A
  (`jleague`) does both steps in its own program, which shows what the
  module does; the core does the same for the original. How the real
  module sees the game's writes, and how long it takes, are not known.
- **Jurassic Park's drive board.** At power-on the game sends eight test
  patterns to the motion drive board and waits for its answers. The
  drive board's own program is known, and the core answers each pattern
  as that program does, within about two milliseconds. How fast the real
  board answers, and what answered on the conversion cabinet (whose set
  has no drive board), are not known; the game cannot tell the
  difference. (MAME instead patches the game's program to skip the check;
  the core runs the program unchanged.) The seat's motion commands are
  received and ignored.
- **Sprite group modes 0-3 (F1 Super Lap, Dragon Ball Z).** In these mixer modes the top
  bit of a sprite pixel's priority group comes from bit 15 of the sprite's
  colour word. The core follows current MAME (mamedev/mame#16651), which
  changed this on the evidence of game pictures; the hardware notes mark
  that bit unused, and the sprite chip and the mixer are separate chips,
  so how the real board does it is not known. No other game here uses
  these modes.
- **Rad Mobile's A/D board.** The converter takes the wheel and pedal
  positions as they are when the game asks for a channel, as MAME does. The
  real chip converts continuously, so its value can be up to one conversion
  period old; the period is not documented here.
- **The V60's task switching (Slip Stream).** Slip Stream's program is a
  small multitasking kernel built on the V60's own task instructions
  (LDTASK, STTASK, CHLVL). The core follows NEC's manual, which leaves the
  interrupt enable bit unchanged when CHLVL enters the kernel; MAME clears
  it. How many cycles a task switch takes is not documented.
- **Not implemented**: the parts of the V25 that the Golden Axe and Arabian
  Fight protection programs do not use.

No real System 32 board was available to this project, so none of the
behaviour above has been measured against one. Measurements from real boards
are welcome.

The core was developed simulation-first, with AI assistance, under human
review and testing on real MiSTer hardware.

## Building

Open `S32.qpf` in Quartus Prime Lite 17.0.2 and compile, or run
`quartus_sh --flow compile S32`. The bitstream is `output_files/S32.rbf`.

- Add source files by editing `files.qip`, not through the Quartus GUI.
- If a compile writes the full pin list back into `S32.qsf`, restore the
  file from git.
- The design fills most of the FPGA. The tightest timing path is in the
  MiSTer framework's HDMI scaler; if a change leaves it slightly negative,
  try another `SEED` value in `S32.qsf`. Quartus reports a successful
  compile and writes an RBF even when timing is not met, so check the
  timing report after every build.

## Repository layout

```text
S32.qpf / .qsf / .sdc / .srf   Quartus project
S32.sv                         glue between the MiSTer framework and the core
files.qip                      source file list
rtl/
  v60/                         NEC V60 CPU
  sys32/                       board logic: bus, interrupts, I/O, EEPROM,
                               V25 protection, SDRAM and DDR3 memory system
  video/                       tilemaps, sprites, mixer and video timing
  sound/                       sound CPU section, PCM chip and mixing
    jt12/  tv80/               vendored YM3438 and Z80 cores
  pll.v  pll.qip  pll/         PLL megafunction
sys/                           MiSTer framework, unmodified
releases/                      dated RBF and MRA files
  _alternatives/<game>/        regional sets
```

`sys/` is an unmodified copy of
[Template_MiSTer](https://github.com/MiSTer-devel/Template_MiSTer) at commit
`3ea1134` (2026-08-26). Each RTL file's header says what it models and which
references it follows: the schematics, Charles MacDonald's notes (`s32tech`)
or a MAME source file (`segas32.cpp`, `segas32_v.cpp`, and so on).

## Credits

- Charles MacDonald: the System 32 hardware notes, without which this core
  could not have been built.
- The MAME team: the `segas32` driver and the V60, V25 and sound-chip cores,
  used as the behavioural baseline and as the reference for every simulation
  comparison.
- Jose Tejada (jotego): jt12, the YM3438 FM core.
- Guy Hutchison and Daniel Wallner: tv80, the Z80 core.
- Alexey Melnikov (Sorgelig) and the MiSTer-devel contributors: the MiSTer
  framework.

Core by **RetroShrimp**.

## Licence

GPL-3.0-or-later. See `LICENSE`, and `NOTICE.md` for the third-party
components and their licences. *Golden Axe*, *Holosseum*, *Super Visual Football*,
*Super Visual Soccer*, *Arabian Fight*, *Burning Rival*, *Dark Edge*, *SegaSonic The Hedgehog*, *Sonic the Hedgehog*, *Rad Mobile*, *Rad Rally*, *F1 Super Lap*, *F1 Exhaust Note*, *Air Rescue* and *System 32* are trademarks of SEGA; *F1* is a trademark of Formula One Licensing B.V.; *Dragon Ball Z* is a trademark of Bird Studio/Shueisha and Toei Animation; *Jurassic Park* is a trademark of Universal City Studios and Amblin Entertainment; *J.League* is a trademark of the Japan Professional Football League; *Spider-Man* is a trademark of Marvel; *Slip Stream* is a trademark of Capcom; *Alien 3* is a trademark of 20th Century Studios. This is an
unaffiliated hardware-preservation project. It contains no ROM data, artwork,
manuals or schematic scans. Use it only with ROMs you are legally entitled to.
