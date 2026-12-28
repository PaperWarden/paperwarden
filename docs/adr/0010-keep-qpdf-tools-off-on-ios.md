# ADR-0010: Keep the qpdf tools off on iOS

**Status:** Accepted  
**Date:** 2026-12-27  
**Deciders:** PaperWarden maintainers (#151)

## Context

On Android, PDFium and qpdf run in an isolated service process that is ended
at the time limit (ADR-0007, ADR-0008). Both ADRs say that iOS offers apps no
separate process. That is no longer true: from iOS 26, an app can contain an
Enhanced Security helper extension, which runs in a process of its own.

We tried it with our own engine code on an iPhone 14 Pro Max with
iOS 27.2.1 (#151):

- **Containment works.** The app keeps running when the helper crashes, and
  the helper reaches neither files nor the network. The app cannot end a stuck
  helper, but a timer inside the helper can.
- **Memory is the problem.** iOS ends the helper at about 35 MB. We could not
  sign it with the entitlement that raises the limit for apps, and an ordinary
  extension has the same limit.
- **PDFium does not fit.** `large-image.pdf` from the corpus (4000 x 4000
  pixels) ended the helper every time.
- **qpdf fits small files only.** We ran every tool on generated PDFs of
  growing size. The largest input that worked five times out of five:

| Tool | Scanned pages | One large picture | Many text pages |
| --- | --- | --- | --- |
| Rotate, Encrypt, Sign, Fill in form | 5.7 MB | 5.0 MB | 6.1 MB |
| Extract | 7.6 MB | 6.0 MB | 5.1 MB |
| Organize | 7.6 MB | 6.0 MB | 8.1 MB |
| Decrypt | 7.6 MB | 6.0 MB | 6.2 MB |
| Merge, two files in total | 3.8 MB | 6.0 MB | 6.1 MB |
| Merge, ten files in total | none (18.9 MB failed) | 6.0 MB | 5.1 MB |
| Privacy | 5.7 MB | 5.0 MB | 3.0 MB |
| Compress, balanced | none (one page, 1.9 MB, failed) | 6.0 MB | 6.1 MB |
| Redact, one page | none (one page, 1.9 MB, failed) | 1.0 MB | 2.0 MB |

Before measuring, we had agreed to build the tools only if 10 MB worked every
time in every tool. It did not. The figures come from one phone and one iOS
version.

## Decision

- **The tools that change files with qpdf stay off on iOS for now**: Merge,
  the PDF tools, Compress, Organize pages, Privacy's clean copy, Sign, Redact,
  Fill in form, and the Batch steps that use them. The app must not offer them
  there as if they worked.
- **They are not run in the app's own process instead.** One hostile file
  could end the whole app, and a stuck job could not be stopped.
- **The viewer is not affected.** PDFium renders in the app process on iOS,
  behind the pre-check and the render bounds, as ADR-0007 accepts (#91, #113).

Not chosen:

- **A limit of about 2 MB, without Compress and Redact.** It would refuse
  ordinary scans of more than one page.
- **Rewriting the jobs to work through a file in pieces.** That is a large
  change to code Android shares, and Compress and Redact would still need a
  whole page picture in memory.

## Consequences

- The iOS app is a viewer with fewer tools than the Android app until this is
  decided again.
- OCR, scan correction and conversion have no iOS service either. This ADR
  does not decide about them.
- **Look at this again** if Apple raises the helper's memory limit or allows
  the entitlement for it, or if the jobs come to need much less memory.
- The trial code and raw results stay on the branches `spike/151-ios-helper`
  and `spike/151-size-limit`, which are not merged.
