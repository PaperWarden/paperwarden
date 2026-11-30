# LibreOffice security advisories, 2025 and 2026

Read from https://www.libreoffice.org/about-us/security/advisories/ on
2026-11-30, by announcement date. The class labels are this study's own:
`import` means memory corruption while importing a file, image or font
format; `active` means macros or scripts; `links` means links, data sources,
media or URLs; `other` covers everything else.

| Announced | CVE | Title (abridged) | Fixed in | Class |
| --- | --- | --- | --- | --- |
| 2026-11-30 | CVE-2026-126796 | Embedded database registered under a document-chosen name | 26.8.3 | other |
| 2026-11-30 | CVE-2026-104815 | Local text file read through a Calc data source | 26.8.2 | links |
| 2026-11-30 | CVE-2026-5202 | Linked content loaded before link updates are allowed | 26.8.2 | links |
| 2026-11-30 | CVE-2026-63271 | Local file copied in through sounds and SVG images | 26.8.2 | links |
| 2026-11-16 | CVE-2026-100101 | Command injection through file name when emailing | 26.2.7/26.8.2 | active |
| 2026-11-16 | CVE-2026-101351 | Uninitialized memory in PICT import | 26.2.7/26.8.2 | import |
| 2026-11-16 | CVE-2026-101352 | Macros run from document shortcuts, menus, toolbars | 26.2.7/26.8.2 | active |
| 2026-11-16 | CVE-2026-101353 | Arbitrary file creation through embedded HSQLDB | 26.2.7/26.8.2 | other |
| 2026-11-16 | CVE-2026-101892 | Code execution through ODF form control import | 26.2.7/26.8.2 | active |
| 2026-11-16 | CVE-2026-101929 | Type confusion loading protected Basic libraries | 26.2.7/26.8.2 | import |
| 2026-11-16 | CVE-2026-101930 | Macros bound to HTML document events without check | 26.2.7/26.8.2 | active |
| 2026-11-16 | CVE-2026-101933 | Out-of-bounds write loading protected Basic libraries | 26.2.7/26.8.2 | import |
| 2026-11-16 | CVE-2026-104007 | Code execution through a database document's JDBC driver path | 26.2.7/26.8.2 | links |
| 2026-11-16 | CVE-2026-104692 | Code execution through Java calls in HSQLDB | 26.2.7/26.8.2 | active |
| 2026-11-16 | CVE-2026-104920 | Remote Java code loaded through Calc data links | 26.2.7/26.8.2 | links |
| 2026-11-16 | CVE-2026-104933 | Local file disclosure through embedded media | 26.2.7/26.8.2 | links |
| 2026-11-16 | CVE-2026-108169 | Code execution through web query files on the command line | 26.2.7/26.8.2 | links |
| 2026-11-16 | CVE-2026-18563 | Out-of-bounds write in CFF font conversion (PDF export) | 26.2.7/26.8.2 | import |
| 2026-11-16 | CVE-2026-84443 | Base document events run macros without check | 26.2.7/26.8.2 | active |
| 2026-11-16 | CVE-2026-97892 | Out-of-bounds write in PDF signature verification | 26.2.7/26.8.2 | import |
| 2026-11-16 | CVE-2026-97894 | Out-of-bounds read in UTF-16 text and DIF import | 26.2.7/26.8.2 | import |
| 2026-11-16 | CVE-2026-97999 | Heap overflow in embedded database migration | 26.2.7/26.8.2 | other |
| 2026-11-16 | CVE-2026-98100 | Out-of-bounds read in HWP picture import | 26.2.7/26.8.2 | import |
| 2026-11-16 | CVE-2026-18564 | Weak random numbers for PDF 2.0 encryption keys | 26.2.6 | other |
| 2026-11-16 | CVE-2026-18566 | Out-of-bounds read in EMF, EMF+ and WMF import | 26.2.6 | import |
| 2026-11-16 | CVE-2026-18565 | Linked background image fetched in stealth mode | 26.2.7/26.8.1 | links |
| 2026-11-16 | CVE-2026-84234 | Out-of-bounds write in PDF import of masked images | 26.2.7/26.8.1 | import |
| 2026-11-16 | CVE-2026-87932 | Arbitrary file write during DOCX export | 26.2.7/26.8.1 | other |
| 2026-11-16 | CVE-2026-106535 | Out-of-bounds write in libvisio VSDX import | libvisio 0.1.11 | import |
| 2026-11-05 | CVE-2026-76181 | Heap overflow in dBASE index import | 26.2.6/26.8.1 | import |
| 2026-10-05 | CVE-2026-63266 | Arbitrary file write via calcext data mappings, SQL, Firebird backup | 26.2.5/26.8.0 | other |
| 2026-10-05 | CVE-2026-63267 | LFI and SSRF via calcext data mappings, CSV provider | 26.2.5/26.8.0 | links |
| 2026-10-05 | CVE-2026-63268 | LFI via calcext data mappings, SQL provider, flat-file href | 26.2.5/26.8.0 | links |
| 2026-10-05 | CVE-2026-63269 | LFI and SSRF via GStreamer and HLS playlists | 26.2.5/26.8.0 | links |
| 2026-10-05 | CVE-2026-63270 | Environment and ini-file leaks | 26.2.5/26.8.0 | links |
| 2026-10-05 | CVE-2026-63277 | RCE via calcext data mappings, SQL provider, JDBC | 26.2.5/26.8.0 | links |
| 2026-09-21 | CVE-2026-63272 | Heap overflow in WMF text record import | 26.2.5 | import |
| 2026-09-21 | CVE-2026-63273 | Heap overflow in PDF import encryption handling | 26.2.5 | import |
| 2026-09-21 | CVE-2026-63274 | Heap overflow in PDF import stream handling | 26.2.5 | import |
| 2026-09-21 | CVE-2026-63275 | Stack overflow in CFF font hint handling | 26.2.5 | import |
| 2026-09-21 | CVE-2026-63276 | Stack overflow in CFF to Type 1 conversion | 26.2.5 | import |
| 2026-09-21 | CVE-2026-63278 | Package URLs exfiltrate INI values and environment | 26.2.5 | links |
| 2026-09-21 | CVE-2026-63279 | Out-of-bounds read in PICT import | 26.2.5 | import |
| 2026-08-21 | CVE-2022-30190 | Microsoft shell handler hyperlinks no longer passed on | 25.8.5/26.2.1 | links |
| 2026-06-15 | CVE-2026-8356 | Stack overflow in PPT import | 26.2.4 | import |
| 2026-06-15 | CVE-2026-8357 | Heap overflow in Calc formula compilation | 26.2.4 | other |
| 2026-06-15 | CVE-2026-8358 | Heap overflow in spreadsheet tracked-changes import | 26.2.4 | import |
| 2026-06-15 | CVE-2026-6040 | Use-after-free in ODF number-format parsing | 26.2.3/25.8.7 | import |
| 2026-06-15 | CVE-2026-6039 | Heap overflow in DXF polyline import | 26.2.3/25.8.7 | import |
| 2026-06-15 | CVE-2026-6045 | Heap overflow in EMF+ gradient brush import | 26.2.3/25.8.7 | import |
| 2026-06-15 | CVE-2026-6047 | Heap overflow in OOXML text box import | 26.2.3/25.8.7 | import |
| 2026-05-06 | CVE-2026-4430 | Heap overflow in AgileEngine (OOXML decryption) | 26.2.3/25.8.7 | import |
| 2025-12-15 | CVE-2025-14714 | TCC bypass via bundled interpreter | 25.2.4 | active |
| 2025-04-27 | CVE-2025-2866 | PDF signature forgery, adbe.pkcs7.sha1 | 24.8.6/25.2.2 | other |
| 2025-03-04 | CVE-2025-1080 | Macro URL arbitrary script execution | 24.8.5/25.2.1 | active |
| 2025-02-25 | CVE-2025-0514 | Executable Windows path hyperlinks | 24.8.5 | links |
| 2025-01-07 | CVE-2024-12426 | URL fetching exfiltrates INI values and environment | 24.8.4 | links |
| 2025-01-07 | CVE-2024-12425 | Path traversal to arbitrary .ttf write | 24.8.4 | other |

Totals: 58 (2026: 52, 2025: 6). import 24, active 8, links 17, other 9.
Earlier years on the same page: 2022: 5, 2023: 5, 2024: 4.
