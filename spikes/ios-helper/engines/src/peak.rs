//! `peak TOOL KIND MB`: one job on this Mac, for `/usr/bin/time -l`. With
//! `make` as the tool it only makes the input. A first idea, no more: the
//! input is read from a file, as the service does.

fn main() {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let [step, tool, kind, size] = arguments.as_slice() else { panic!("make|run TOOL KIND MB") };
    let folder = std::env::temp_dir().join("trial-peak");
    let name = |n: usize| folder.join(format!("{tool}-{kind}-{size}-{n}.pdf"));
    if step == "make" {
        std::fs::create_dir_all(&folder).unwrap();
        for (n, one) in trial_engines::inputs(tool, kind, size.parse::<usize>().unwrap() << 20).iter().enumerate() {
            std::fs::write(name(n), one).unwrap();
        }
        let pages = trial_engines::pages(&std::fs::read(name(0)).unwrap());
        std::fs::write(folder.join(format!("{tool}-{kind}-{size}.pages")), if tool == "decrypt" { "1".into() } else { pages.to_string() }).unwrap();
        return;
    }
    let pages = std::fs::read_to_string(folder.join(format!("{tool}-{kind}-{size}.pages"))).unwrap().parse().unwrap();
    // Mapped inputs would count for nothing: qpdf's own memory only.
    let documents: Vec<Vec<u8>> = (0..10).map_while(|n| std::fs::read(name(n)).ok()).collect();
    let inputs: Vec<&[u8]> = documents.iter().map(Vec::as_slice).collect();
    let mut output = std::fs::File::create(folder.join(format!("{tool}-{kind}-{size}.out"))).unwrap();
    println!("{:?} {pages} pages", trial_engines::run(tool, &inputs, &mut output, pages, None));
}
