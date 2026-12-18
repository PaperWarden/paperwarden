# Supported Formats

No capability is marked stable without Android and iOS corpus evidence. Empty rows
are intentional: the project is in feasibility work and makes no support claim yet.

| Format/family | View | Import | Export | Android | iOS | Corpus | Status |
| --- | --- | --- | --- | --- | --- | --- | --- |
| PDF / PDF-A | Planned | Planned | Planned | Untested | Untested | Missing | Research |
| DOC / DOCX / ODT / RTF | Planned | Planned | Planned | Untested | Untested | Missing | Research |
| XLS / XLSX / ODS / CSV / TSV | Planned | Planned | Planned | Untested | Untested | Missing | Research |
| PPT / PPTX / ODP | Planned | Planned | Planned | Untested | Untested | Missing | Research |
| TXT / Markdown / HTML | Planned | Planned | Planned | Untested | Untested | Missing | Research |
| EPUB | Candidate | Candidate | Candidate | Untested | Untested | Missing | Research |
| JPG / PNG / WebP / TIFF / BMP | Planned | Planned | Planned | Untested | Untested | Missing | Research |
| HEIC / SVG | Candidate | Candidate | Candidate | Untested | Untested | Missing | Research |

Statuses: `Research`, `Experimental`, `Beta`, `Stable`, `Unsupported`.

## Conversions in the app

Convert (#126) offers only pairs whose output the app checks, with engines
already accepted. They are `Experimental`: Android only, and the iOS
service is still to come.

| From | To | Engine | Output check |
| --- | --- | --- | --- |
| PDF | PNG or JPEG, one per page | PDFium (render service), safe-Rust encoders | PPM verified, encoded by PaperWarden |
| PDF | Plain text (UTF-8) | PDFium text extraction | Text only, written by PaperWarden |
| PNG or JPEG | PNG or JPEG | `png`, `zune-jpeg`, `jpeg-encoder` in the image service | Format, size and completeness, without decoding |
| PNG or JPEG | PDF | Images to PDF (#121) | PDF pre-check |

Office formats (DOC, DOCX, ODT, XLS, XLSX, PPT, PPTX and the rest) are not
converted: no engine is adopted (PW-013, PW-014).

