# Uniform: the 0.2.0 interface

Status: approved by both maintainers on 2027-01-01, from 60 screen drawings.

## Why

The 0.1.0 interface works but looks like any other app: cards, chips and grey
icon rows. 0.2.0 gives PaperWarden its own look and makes its main job, making
a protected copy, one flow instead of three tools.

## The idea

Every screen is a sheet of paper, and its bottom edge is a warden's jacket.
The jacket holds the main action, or the tabs. A protected document wears the
same jacket in lists, so what is protected can be seen at a glance.

- **Sheet screens** are a white page with a folded corner. They are for
  choosing and filling in.
- **Desk screens** show a document lying on the uniform's light colour. They
  are for looking at pages.
- **The jacket** is the only main button on a screen and holds one action, or
  the tabs. A second choice is an underlined link, at the top right or under
  the text. Disabled, it loses its colour and its button is hollow.
- **Uniforms**: six pairs of colours the user can pick, each with a matching
  app icon. Light, dark or the system's setting stays a separate choice.

## Rules for building it

- Colours come from `Palette`, sizes from `tokens.dart`, shapes from
  `widgets/jacket.dart`. Screens hold no colour or path of their own.
- Four text sizes: 28, 20, 16 and 14, in Schibsted Grotesk, bundled with its
  licence. The wordmark on the lock screen is 36. Nothing is fetched.
- Text grows to 200 % without being cut: words wrap, the jacket grows, and
  what was side by side goes one under the other.
- Anything that can be tapped is at least 48 by 48.
- A choice is never shown by colour alone.
- Motion is short, explains what happened, and is off when the system asks
  for less motion.
- Not used: mascots, rounded cards, tinted message boxes, icon-and-chevron
  rows, switches, slogans, and shields as a verdict on a file.

## Behaviour that is new

1. **Put on guard** takes one PDF through black out, hidden details and a
   password, in that order, and saves one copy. Each step is the engine job
   that exists today; the copy between steps is app-private and deleted. If a
   step fails, nothing is saved.
2. **On guard** is remembered with the document in the local list (ADR-0009).
   It records what was done: how many places were blacked out, whether hidden
   details were removed and whether it has a password, nothing about what is in
   it. Forgetting the files forgets this too.
3. **PDFs with a password open.** The password is asked every time, held in
   memory for that one job and never stored. The engine's isolated service
   makes an unprotected app-private copy, which is deleted when the viewer
   closes and by the clean-up at the next start.
4. **First pages in the list** are drawn from the file each time and never
   saved. A document on guard shows a blank page instead.
5. **Papers and Tools** are the two tabs, with Scan between them. Settings and
   search are at the top.
6. **Every tool has its own page first**, Scan included. A setting skips those
   pages, and then a tool asks for a file, or opens the camera, at once.
7. **Nothing is lost by going back.** A screen with boxes, moved pages, answers
   or a signature on it, or a result that is not saved, asks first.

## Approaches considered

- Recolour the existing widgets: cheap, but keeps the layout that looks like
  every other app.
- A new navigation and state layer as well: a cleaner slate, but it would put
  well-tested behaviour at risk for no visible gain.
- **Chosen:** new shared parts and new screen layouts, over the existing
  backends and state handling. Engine calls, clean-up and refusals stay as
  they are, and their tests keep checking them.

## Not in this change

Conversions PaperWarden does not do yet, and the tools that are still missing
on iPhone (ADR-0010).
