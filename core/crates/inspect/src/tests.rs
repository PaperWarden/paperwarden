use std::path::Path;

use super::*;

fn corpus(relative: &str) -> Vec<u8> {
    std::fs::read(
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../tests/corpus")
            .join(relative),
    )
    .expect("a corpus file")
}

fn run(data: &[u8], name: Option<&str>) -> Report {
    inspect(data, name, &CancellationToken::new()).expect("not cancelled")
}

fn kinds(report: &Report) -> Vec<FindingKind> {
    report.findings.iter().map(|finding| finding.kind).collect()
}

fn details(report: &Report, kind: FindingKind) -> &[String] {
    &report
        .findings
        .iter()
        .find(|finding| finding.kind == kind)
        .expect("the finding")
        .details
}

#[test]
fn ordinary_files_have_no_findings() {
    for (path, name, kind) in [
        ("valid/office/minimal.docx", "a.docx", FileKind::Word),
        ("valid/office/minimal.xlsx", "a.xlsx", FileKind::Excel),
        ("valid/office/minimal.odt", "a.odt", FileKind::OpenDocument),
        ("valid/archive/two-files.zip", "a.zip", FileKind::Zip),
        (
            "valid/archive/legacy-cp437-name.zip",
            "a.zip",
            FileKind::Zip,
        ),
        ("valid/archive/utf8-names.zip", "a.zip", FileKind::Zip),
        ("valid/image/2x2.png", "a.png", FileKind::Image),
        ("valid/image/2x2.bmp", "a.bmp", FileKind::Image),
        ("valid/image/8x8.jpg", "a.JPG", FileKind::Image),
        ("valid/image/8x8.tiff", "a.tiff", FileKind::Image),
        ("valid/image/8x8.webp", "a.webp", FileKind::Image),
        ("valid/minimal.txt", "a.txt", FileKind::Text),
        ("valid/pdf/one-page.pdf", "a.pdf", FileKind::Pdf),
    ] {
        let report = run(&corpus(path), Some(name));
        assert_eq!((report.kind, kinds(&report)), (kind, vec![]), "{path}");
    }
}

#[test]
fn hostile_files_are_reported_for_what_they_do() {
    for (path, kind, finding) in [
        (
            "office/macro-part.docm",
            FileKind::Word,
            FindingKind::Macros,
        ),
        (
            "office/remote-template.docx",
            FileKind::Word,
            FindingKind::RemoteContent,
        ),
        (
            "office/macro-renamed-part.docx",
            FileKind::Word,
            FindingKind::Macros,
        ),
        (
            "office/objects-renamed-parts.docx",
            FileKind::Word,
            FindingKind::ActiveX,
        ),
        (
            "office/objects-renamed-parts.docx",
            FileKind::Word,
            FindingKind::EmbeddedObjects,
        ),
        (
            "office/remote-template-entity.docx",
            FileKind::Word,
            FindingKind::RemoteContent,
        ),
        (
            "office/xml-entity-expansion.xlsx",
            FileKind::Excel,
            FindingKind::EntityDeclarations,
        ),
        (
            "office/xml-external-entity.docx",
            FileKind::Word,
            FindingKind::EntityDeclarations,
        ),
        (
            "archive/absolute-path.zip",
            FileKind::Zip,
            FindingKind::UnsafePaths,
        ),
        (
            "archive/backslash-traversal.zip",
            FileKind::Zip,
            FindingKind::UnsafePaths,
        ),
        (
            "archive/path-traversal.zip",
            FileKind::Zip,
            FindingKind::UnsafePaths,
        ),
        (
            "archive/bidi-filename.zip",
            FileKind::Zip,
            FindingKind::DisguisedEntries,
        ),
        (
            "archive/case-collision.zip",
            FileKind::Zip,
            FindingKind::DuplicateEntries,
        ),
        (
            "archive/duplicate-names.zip",
            FileKind::Zip,
            FindingKind::DuplicateEntries,
        ),
        (
            "archive/nested-depth-6.zip",
            FileKind::Zip,
            FindingKind::NestedArchives,
        ),
        (
            "archive/symlink-entry.zip",
            FileKind::Zip,
            FindingKind::LinkEntries,
        ),
        (
            "archive/zip-bomb.zip",
            FileKind::Zip,
            FindingKind::ExpandsTooMuch,
        ),
        (
            "image/huge-dimensions.png",
            FileKind::Image,
            FindingKind::HugeImage,
        ),
        (
            "svg/script-and-external-refs.svg",
            FileKind::Svg,
            FindingKind::Scripts,
        ),
        (
            "svg/script-and-external-refs.svg",
            FileKind::Svg,
            FindingKind::RemoteContent,
        ),
        (
            "html/remote-resources.html",
            FileKind::WebPage,
            FindingKind::Scripts,
        ),
        (
            "html/remote-resources.html",
            FileKind::WebPage,
            FindingKind::RemoteContent,
        ),
        (
            "html/remote-resources.html",
            FileKind::WebPage,
            FindingKind::WebLinks,
        ),
        (
            "html/disguised-script-and-css.html",
            FileKind::WebPage,
            FindingKind::Scripts,
        ),
        (
            "html/disguised-script-and-css.html",
            FileKind::WebPage,
            FindingKind::RemoteContent,
        ),
    ] {
        let report = run(&corpus(&format!("security/{path}")), None);
        assert_eq!(report.kind, kind, "{path}");
        assert!(kinds(&report).contains(&finding), "{path}: {report:?}");
    }
    for path in ["remote-template.docx", "remote-template-entity.docx"] {
        let remote = run(&corpus(&format!("security/office/{path}")), None);
        assert_eq!(
            details(&remote, FindingKind::RemoteContent),
            ["paperwarden.invalid"],
            "{path}"
        );
    }
}

/// A ZIP of stored `parts`.
fn package(parts: &[(&str, &str)]) -> Vec<u8> {
    let (mut data, mut directory) = (Vec::new(), Vec::new());
    for (name, body) in parts {
        let offset = u32::try_from(data.len()).unwrap();
        let length = u16::try_from(name.len()).unwrap();
        let size = u32::try_from(body.len()).unwrap();
        // The fields both headers share: no flags, stored, no CRC checked.
        let mut fields = vec![0; 12];
        fields.extend(size.to_le_bytes());
        fields.extend(size.to_le_bytes());
        fields.extend(length.to_le_bytes());
        fields.extend([0, 0]);
        data.extend(b"PK\x03\x04\x14\0");
        data.extend(&fields);
        data.extend(name.as_bytes());
        data.extend(body.as_bytes());
        directory.extend(b"PK\x01\x02\x14\0\x14\0");
        directory.extend(&fields);
        directory.extend([0; 10]);
        directory.extend(offset.to_le_bytes());
        directory.extend(name.as_bytes());
    }
    let start = u32::try_from(data.len()).unwrap();
    let size = u32::try_from(directory.len()).unwrap();
    let count = u16::try_from(parts.len()).unwrap();
    data.extend(directory);
    data.extend(b"PK\x05\x06\0\0\0\0");
    data.extend(count.to_le_bytes());
    data.extend(count.to_le_bytes());
    data.extend(size.to_le_bytes());
    data.extend(start.to_le_bytes());
    data.extend([0, 0]);
    data
}

#[test]
fn macros_are_found_by_type_whatever_the_part_is_called() {
    const TYPES: &str = "[Content_Types].xml";
    let plain = "<Types><Default Extension='bin' ContentType='application/octet-stream'/></Types>";
    let document = ("word/document.xml", "<w:document/>");
    let bin = ("word/data.bin", "inert");
    // Each says it on its own, also with a character reference in the type.
    for (types, relationships) in [
        ("<Types><Override PartName='/word/data.bin' ContentType='application/vnd.ms-office.vbaProject'/></Types>", "<Relationships/>"),
        ("<Types><Default Extension='bin' ContentType='application/vnd.ms-office.vbaProject'/></Types>", "<Relationships/>"),
        ("<Types><Override PartName='/word/data.bin' ContentType='application/vnd.ms-office.&#x76;baProject'/></Types>", "<Relationships/>"),
        (plain, "<Relationships><Relationship Type='http://schemas.microsoft.com/office/2006/relationships/vbaProject' Target='data.bin'/></Relationships>"),
        ("<Types><Override PartName='/word/data.bin' ContentType='application/vnd.ms-excel.macrosheet+xml'/></Types>", "<Relationships/>"),
        (plain, "<Relationships><Relationship Type='http://schemas.microsoft.com/office/2006/relationships/xlMacrosheet' Target='data.bin'/></Relationships>"),
    ] {
        let rels = ("word/_rels/document.xml.rels", relationships);
        let report = run(&package(&[(TYPES, types), document, rels, bin]), None);
        assert_eq!(report.kind, FileKind::Word);
        assert_eq!(kinds(&report), [FindingKind::Macros], "{types} {relationships}");
    }
    let named = run(&corpus("security/office/macro-renamed-part.docx"), None);
    assert_eq!(details(&named, FindingKind::Macros), ["word/data.bin"]);
    // An ordinary binary part is no macro.
    let rels = ("word/_rels/document.xml.rels", "<Relationships/>");
    let ordinary = run(&package(&[(TYPES, plain), document, rels, bin]), None);
    assert_eq!(kinds(&ordinary), []);
}

#[test]
fn controls_and_objects_are_found_by_type_whatever_the_part_is_called() {
    const TYPES: &str = "[Content_Types].xml";
    const PLAIN: &str = "<Types/>";
    const NONE: &str = "<Relationships/>";
    const OFFICE: &str = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
    let relationship = |kind: &str, more: &str| {
        format!(
            "<Relationships><Relationship Type='{kind}' Target='data.bin'{more}/></Relationships>"
        )
    };
    let report = |types: &str, relationships: &str| {
        run(
            &package(&[
                (TYPES, types),
                ("word/document.xml", "<w:document/>"),
                ("word/_rels/document.xml.rels", relationships),
                ("word/data.bin", "inert"),
            ]),
            None,
        )
    };
    for (kind, finding) in [
        (
            "application/vnd.ms-office.activeX+xml",
            FindingKind::ActiveX,
        ),
        ("application/vnd.ms-office.activeX", FindingKind::ActiveX),
        (
            "application/vnd.ms-office.active&#88;",
            FindingKind::ActiveX,
        ),
        (
            "application/vnd.openxmlformats-officedocument.oleObject",
            FindingKind::EmbeddedObjects,
        ),
    ] {
        for types in [
            format!("<Types><Override PartName='/word/data.bin' ContentType='{kind}'/></Types>"),
            format!("<Types><Default Extension='bin' ContentType='{kind}'/></Types>"),
        ] {
            assert_eq!(kinds(&report(&types, NONE)), [finding], "{types}");
        }
    }
    for (kind, finding) in [
        (format!("{OFFICE}/control"), FindingKind::ActiveX),
        (
            "http://purl.oclc.org/ooxml/officeDocument/relationships/control".to_owned(),
            FindingKind::ActiveX,
        ),
        (
            "http://schemas.microsoft.com/office/2006/relationships/activeXControlBinary"
                .to_owned(),
            FindingKind::ActiveX,
        ),
        (format!("{OFFICE}/oleObject"), FindingKind::EmbeddedObjects),
        (format!("{OFFICE}/package"), FindingKind::EmbeddedObjects),
    ] {
        let found = report(PLAIN, &relationship(&kind, ""));
        assert_eq!(kinds(&found), [finding], "{kind}");
    }
    let named = run(&corpus("security/office/objects-renamed-parts.docx"), None);
    assert_eq!(details(&named, FindingKind::ActiveX), ["word/one.xml"]);
    assert_eq!(
        details(&named, FindingKind::EmbeddedObjects),
        ["word/two.bin"]
    );

    // A linked object is outside the file, not inside it.
    let linked = relationship(&format!("{OFFICE}/oleObject"), " TargetMode='External'");
    assert_eq!(kinds(&report(PLAIN, &linked)), [FindingKind::RemoteContent]);
    // Neither a form control of Excel's own nor printer settings are either.
    for kind in ["ctrlProp", "printerSettings"] {
        let ordinary = relationship(&format!("{OFFICE}/{kind}"), "");
        assert_eq!(kinds(&report(PLAIN, &ordinary)), [], "{kind}");
    }
    // Declaring a type for an extension no part has means nothing is there.
    let unused = "<Types><Default Extension='ole' ContentType='application/vnd.openxmlformats-officedocument.oleObject'/></Types>";
    assert_eq!(kinds(&report(unused, NONE)), []);
}

#[test]
fn many_types_for_many_parts_take_a_bounded_time() {
    let unused = "<Default Extension='x' ContentType='application/vnd.openxmlformats-officedocument.oleObject'/>";
    let types = format!("<Types>{}</Types>", unused.repeat(100_000));
    let names: Vec<String> = (0..9_000).map(|n| format!("word/part{n}.bin")).collect();
    let mut parts = vec![("[Content_Types].xml", types.as_str())];
    parts.extend(names.iter().map(|name| (name.as_str(), "")));
    let data = package(&parts);
    let started = std::time::Instant::now();
    assert_eq!(run(&data, None).kind, FileKind::Word);
    assert!(started.elapsed().as_secs() < 5, "{:?}", started.elapsed());
}

#[test]
fn many_lists_of_types_take_a_bounded_time() {
    let mut parts = vec![("word/document.xml", "<w:document/>")];
    parts.extend(std::iter::repeat_n(
        ("[Content_Types].xml", "<Types/>"),
        20_000,
    ));
    let data = package(&parts);
    let started = std::time::Instant::now();
    assert_eq!(run(&data, None).kind, FileKind::Word);
    assert!(started.elapsed().as_secs() < 5, "{:?}", started.elapsed());
}

#[test]
fn an_embedded_object_in_opendocument_is_found_whatever_its_name() {
    let report = |content: &str| {
        run(
            &package(&[
                ("mimetype", "application/vnd.oasis.opendocument.text"),
                ("META-INF/manifest.xml", "<manifest:manifest/>"),
                ("content.xml", content),
                ("data/content.xml", "<office:document-content/>"),
            ]),
            None,
        )
    };
    for tag in ["draw:object", "draw:object-ole"] {
        let found = report(&format!(
            "<office:body><{tag} xlink:href='./data'/></office:body>"
        ));
        assert_eq!(kinds(&found), [FindingKind::EmbeddedObjects], "{tag}");
    }
    let picture = report("<office:body><draw:image xlink:href='./data'/></office:body>");
    assert_eq!(kinds(&picture), []);
    let linked =
        report("<office:body><draw:object xlink:href='https://cdn.example/a.ods'/></office:body>");
    assert_eq!(kinds(&linked), [FindingKind::RemoteContent]);
}

#[test]
fn references_in_attributes_are_decoded_once() {
    use markup::unescape;
    for (written, meant) in [
        ("&#69;xternal", "External"),
        ("&#x45;xterna&#X6c;", "External"),
        ("&#0000000000069;xternal", "External"),
        ("a&amp;b &lt;&gt;&quot;&apos;", "a&b <>\"'"),
        // Once: what comes out is not read again.
        ("&amp;#69;", "&#69;"),
        // Browsers accept a missing `;`.
        ("&#106avascript:", "javascript:"),
        ("java&Tab;script&colon;", "java\tscript:"),
        // Not references, or ones only the document defines.
        ("a & b &unknown; &#; &#x; &", "a & b &unknown; &#; &#x; &"),
        (
            "&#x110000; &#xD800; &#99999999999999999999;",
            "\u{FFFD} \u{FFFD} \u{FFFD}",
        ),
        ("&\u{e9};&#\u{e9};", "&\u{e9};&#\u{e9};"),
    ] {
        assert_eq!(unescape(written), meant, "{written}");
    }
}

#[test]
fn a_hostile_page_takes_a_bounded_time() {
    for unit in [
        "&#0",
        "&#",
        "&",
        "url(",
        "url('",
        "@import ",
        "@import '",
        "<a b=&#1;",
    ] {
        for (start, end) in [("<html><p style=\"", "\">"), ("<html><style>", "</style>")] {
            let page = format!("{start}{}{end}", unit.repeat(2_000_000 / unit.len()));
            let started = std::time::Instant::now();
            run(page.as_bytes(), None);
            assert!(started.elapsed().as_secs() < 5, "{start}{unit}");
        }
    }
}

#[test]
fn scripts_and_remote_styles_in_a_page_are_found_however_they_are_written() {
    for page in [
        "<a href='&#106;avascript:x'>",
        "<a href='&#x6A;avascript:x'>",
        "<a href='java&#10;script:x'>",
        "<a href='java\tscript:x'>",
        "<a href='&#1; javascript:x'>",
        "<a href='javascript&colon;x'>",
    ] {
        let report = run(format!("<html>{page}").as_bytes(), None);
        assert_eq!(kinds(&report), [FindingKind::Scripts], "{page}");
    }
    for page in [
        "<p style='background:url(https://cdn.example/a.png)'>",
        "<p style='background: URL( \"https://cdn.example/a.png\" )'>",
        "<p style='background:url(//cdn.example/a.png)'>",
        "<p style='background:url(&#104;ttps://cdn.example/a.png)'>",
        "<style>p{background:url(x.png), url(https://cdn.example/a.png)}</style>",
        "<style>@import 'https://cdn.example/a.css';</style>",
        "<STYLE>p{background:url(https://cdn.example/a.png",
    ] {
        let report = run(format!("<html>{page}").as_bytes(), None);
        assert_eq!(kinds(&report), [FindingKind::RemoteContent], "{page}");
        assert_eq!(
            details(&report, FindingKind::RemoteContent),
            ["cdn.example"],
            "{page}"
        );
    }
    for page in [
        "<p style='background:url(local.png)'>",
        "<p style='background:url(#shape)'>",
        "<style>p{background:url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg'/>\")}</style>",
        "<p title='a & b'>javascript: is a scheme</p>",
    ] {
        let report = run(format!("<html>{page}").as_bytes(), None);
        assert_eq!(kinds(&report), [], "{page}");
    }
}

#[test]
fn damaged_packages_are_reported() {
    for path in [
        "archive/bad-central-directory.zip",
        "archive/truncated.zip",
        "office/truncated.docx",
    ] {
        let report = run(&corpus(&format!("malformed/{path}")), None);
        assert_eq!(kinds(&report), [FindingKind::Damaged], "{path}");
    }
}

#[test]
fn a_name_is_checked_against_the_content() {
    let program = b"MZ\x90\0 a program";
    let report = run(program, Some("invoice.pdf"));
    assert_eq!(report.kind, FileKind::Program);
    assert_eq!(
        kinds(&report),
        [FindingKind::Program, FindingKind::WrongExtension]
    );
    assert_eq!(details(&report, FindingKind::WrongExtension), [".pdf"]);

    for name in [
        "invoice.pdf.exe",
        "invoice.pdf   .exe",
        "photo\u{202E}gnp.exe",
    ] {
        let report = run(program, Some(name));
        assert_eq!(
            kinds(&report),
            [FindingKind::Program, FindingKind::DisguisedName],
            "{name}"
        );
        let shown = &details(&report, FindingKind::DisguisedName)[0];
        assert!(!shown.contains('\u{202E}'), "{shown}");
    }
    // An honest program is only a program, and a version is no disguise.
    assert_eq!(
        kinds(&run(program, Some("setup-1.2.exe"))),
        [FindingKind::Program]
    );
    // Script text is a program by its name.
    assert_eq!(run(b"echo hello", Some("run.bat")).kind, FileKind::Program);
    assert_eq!(
        run(b"<html><script>x</script>", Some("page.hta")).kind,
        FileKind::Program
    );
    // An unknown extension or none says nothing.
    assert_eq!(kinds(&run(b"hello", Some("notes.xyz"))), []);
    assert_eq!(kinds(&run(b"hello", Some("README"))), []);
}

#[test]
fn older_office_files_say_they_were_not_fully_checked() {
    let mut data = vec![0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];
    data.extend([0; 512]);
    assert_eq!(
        kinds(&run(&data, Some("a.doc"))),
        [FindingKind::NotFullyChecked]
    );
    data.extend("_VBA_PROJECT".encode_utf16().flat_map(u16::to_le_bytes));
    assert_eq!(
        kinds(&run(&data, Some("a.doc"))),
        [FindingKind::Macros, FindingKind::NotFullyChecked]
    );
    assert_eq!(
        kinds(&run(b"{\\rtf1 {\\object\\objdata 00}}", Some("a.rtf"))),
        [FindingKind::EmbeddedObjects, FindingKind::NotFullyChecked]
    );
}

#[test]
fn a_remote_address_is_shown_by_its_host() {
    use markup::remote_host;
    for (address, host) in [
        ("https://example.com/a?b", Some("example.com")),
        ("//cdn.example.com/x.js", Some("cdn.example.com")),
        ("\\\\server\\share", Some("server")),
        ("https://bank.example@evil.example/", Some("evil.example")),
        ("file://server/share", Some("file://server")),
        ("file:///etc/passwd", None),
        ("mailto:me@example.com", None),
        ("#here", None),
    ] {
        assert_eq!(remote_host(address).as_deref(), host, "{address}");
    }
}

#[test]
fn details_are_few_and_short() {
    let links: String = (0..50)
        .map(|n| format!("<a href='https://{n}.{}'>", "x".repeat(300)))
        .collect();
    let report = run(format!("<html>{links}").as_bytes(), None);
    let hosts = details(&report, FindingKind::WebLinks);
    assert_eq!(hosts.len(), MAX_DETAILS);
    assert!(hosts
        .iter()
        .all(|host| host.chars().count() == MAX_DETAIL_CHARS));
}

#[test]
fn cutting_or_changing_a_file_never_panics() {
    for path in [
        "valid/office/minimal.docx",
        "valid/office/minimal.odt",
        "security/office/remote-template.docx",
        "security/svg/script-and-external-refs.svg",
        "security/html/remote-resources.html",
        "security/html/disguised-script-and-css.html",
        "security/office/macro-renamed-part.docx",
        "security/office/objects-renamed-parts.docx",
        "security/office/remote-template-entity.docx",
    ] {
        let data = corpus(path);
        for end in 0..data.len() {
            run(&data[..end], Some("a.docx"));
            let mut changed = data.clone();
            changed[end] ^= 0xFF;
            run(&changed, None);
        }
    }
}

#[test]
fn cancelling_stops_it() {
    let token = CancellationToken::new();
    token.cancel();
    assert_eq!(inspect(b"hello", None, &token), Err(Cancelled));
}

/// A Word file whose `parts` relationship parts all point at `stored`, one
/// deflate stream.
fn shared_parts(stored: &[u8], parts: usize) -> Vec<u8> {
    fn header(out: &mut Vec<u8>, stored: usize, name: &str) {
        out.extend_from_slice(&[0; 8]); // Time, date and checksum.
        out.extend_from_slice(&u32::try_from(stored).unwrap().to_le_bytes());
        out.extend_from_slice(&u32::try_from(stored).unwrap().to_le_bytes());
        out.extend_from_slice(&u16::try_from(name.len()).unwrap().to_le_bytes());
        out.extend_from_slice(&[0; 2]);
    }
    let mut data = b"PK\x03\x04\x14\0\0\0\x08\0".to_vec();
    header(&mut data, stored.len(), "a");
    data.push(b'a');
    data.extend_from_slice(stored);
    let start = data.len();
    let names = ["[Content_Types].xml".to_owned(), "word/a".to_owned()]
        .into_iter()
        .chain((0..parts).map(|part| format!("word/{part}.rels")));
    let mut count = 0_u16;
    for name in names {
        data.extend_from_slice(b"PK\x01\x02\x14\0\x14\0\0\0\x08\0");
        header(&mut data, stored.len(), &name);
        data.extend_from_slice(&[0; 14]); // No comment, attributes, offset 0.
        data.extend_from_slice(name.as_bytes());
        count += 1;
    }
    let length = data.len() - start;
    data.extend_from_slice(b"PK\x05\x06\0\0\0\0");
    data.extend_from_slice(&count.to_le_bytes());
    data.extend_from_slice(&count.to_le_bytes());
    data.extend_from_slice(&u32::try_from(length).unwrap().to_le_bytes());
    data.extend_from_slice(&u32::try_from(start).unwrap().to_le_bytes());
    data.extend_from_slice(&[0; 2]);
    data
}

#[test]
fn parts_that_fail_or_hold_nothing_still_spend_the_budget() {
    // Expands to 1 MiB and then breaks off.
    let mut broken = miniz_oxide::deflate::compress_to_vec(&vec![b' '; 1 << 20], 6);
    broken.truncate(broken.len() - 4);
    // Blocks of nothing: much to read, no output.
    let mut empty = [0, 0, 0, 0xFF, 0xFF].repeat(200_000);
    empty.extend_from_slice(&[1, 0, 0, 0xFF, 0xFF]);

    for stored in [broken, empty] {
        let data = shared_parts(&stored, 3);
        let token = CancellationToken::new();
        let mut job = Job {
            findings: Vec::new(),
            budget: INFLATE_BUDGET,
            token: &token,
        };
        let kind = office::inspect_zip(&data, &mut job).unwrap();
        assert_eq!(kind, FileKind::Word);
        // The three parts and the content types.
        assert!(INFLATE_BUDGET - job.budget >= 4_000_000, "{}", job.budget);
    }
}
