mod common;

use common::{Rng, TestResult, Vars, format_of, lookup_in, run_envsubst};
use rigforge_core::unit::render;

const SET: &Vars = &[
    ("RF_A", Some(b"alpha")),
    ("RF_B", Some(b"")),
    ("RF_A1", Some(b"$RF_A${RF_B}")),
    ("_rf_x", Some(b"\xff\xfe z")),
    ("RF_C", None),
    ("q", Some(b"cue")),
    ("1A", Some(b"one")),
];

const NAMES: [&str; 5] = ["RF_A", "RF_B", "RF_A1", "_rf_x", "RF_C"];

fn both(template: &[u8], names: &[&str]) -> Result<(Vec<u8>, Vec<u8>), String> {
    let real = run_envsubst(&format_of(names), template, SET)?;
    let native = render(template, names, lookup_in(SET));
    Ok((native, real))
}

fn same(template: &[u8], names: &[&str]) -> TestResult {
    let (native, real) = both(template, names)?;
    if native != real {
        return Err(format!(
            "{:?} over {names:?}: native {:?}, envsubst {:?}",
            String::from_utf8_lossy(template),
            String::from_utf8_lossy(&native),
            String::from_utf8_lossy(&real)
        ));
    }
    Ok(())
}

fn renders(template: &str, names: &[&str], want: &str) -> TestResult {
    let got = render(template.as_bytes(), names, lookup_in(SET));
    if got != want.as_bytes() {
        return Err(format!(
            "{template:?}: got {:?}, want {want:?}",
            String::from_utf8_lossy(&got)
        ));
    }
    same(template.as_bytes(), names)
}

#[test]
fn listed_names_are_replaced_in_both_forms() -> TestResult {
    renders("a $RF_A b ${RF_A} c", &["RF_A"], "a alpha b alpha c")?;
    renders("[$RF_A][${RF_A}]", &["RF_A", "RF_B"], "[alpha][alpha]")
}

#[test]
fn unset_and_empty_variables_become_nothing() -> TestResult {
    renders("<$RF_C><${RF_C}>", &["RF_C"], "<><>")?;
    renders("<$RF_B><${RF_B}>", &["RF_B"], "<><>")?;
    let none: &Vars = &[];
    let got = render(b"x$RF_A$RF_Q;", &["RF_A", "RF_Q"], lookup_in(none));
    if got != b"x;" {
        return Err(format!(
            "unknown names: {:?}",
            String::from_utf8_lossy(&got)
        ));
    }
    Ok(())
}

#[test]
fn unlisted_references_stay_literal() -> TestResult {
    renders(
        "$RF_A ${RF_A} $HOME ${CREDENTIALS_DIRECTORY}",
        &[],
        "$RF_A ${RF_A} $HOME ${CREDENTIALS_DIRECTORY}",
    )?;
    renders("$RF_A $RF_B", &["RF_A"], "alpha $RF_B")
}

#[test]
fn a_name_is_read_to_its_end() -> TestResult {
    renders("$RF_Ax $RF_A1 $RF_A-", &["RF_A"], "$RF_Ax $RF_A1 alpha-")?;
    renders("$RF_A1", &["RF_A", "RF_A1"], "$RF_A${RF_B}")
}

#[test]
fn a_name_starts_with_a_letter_or_underscore() -> TestResult {
    renders(
        "[$1A][${1A}][$q][${q}]",
        &["1A", "q"],
        "[$1A][${1A}][cue][cue]",
    )
}

#[test]
fn a_substituted_value_is_not_scanned_again() -> TestResult {
    renders("$RF_A1", &["RF_A1", "RF_A"], "$RF_A${RF_B}")
}

#[test]
fn malformed_references_stay_literal() -> TestResult {
    for text in [
        "$",
        "$$",
        "$$RF_A",
        "${",
        "${}",
        "${RF_A",
        "${RF_A-x}",
        "${ RF_A}",
        "$ RF_A",
        "$1",
        "${1}",
        "$-",
        "${RF_A$RF_A}",
        "${$RF_A}",
        "$${RF_A}",
        "$RF_A$",
        "$RF_A${",
        "\\$RF_A",
        "$(RF_A)",
        "$[RF_A]",
        "${RF_A}}",
        "{$RF_A}",
    ] {
        same(text.as_bytes(), &["RF_A", "RF_B"])?;
    }
    renders("$$RF_A", &["RF_A"], "$alpha")?;
    renders("${RF_A", &["RF_A"], "${RF_A")?;
    renders("${RF_A-x}", &["RF_A"], "${RF_A-x}")?;
    renders("$", &["RF_A"], "$")
}

#[test]
fn bytes_that_are_not_text_pass_through() -> TestResult {
    let mut template = vec![0xff, 0x00, b'$', 0x00, 0xc3, 0x28, b'\r', b'\n'];
    template.extend_from_slice(b"$RF_A\x80");
    same(&template, &["RF_A"])?;
    same(b"[$_rf_x]", &["_rf_x"])
}

#[test]
fn the_empty_template_is_empty() -> TestResult {
    renders("", &["RF_A"], "")
}

#[test]
fn random_templates_match_envsubst() -> TestResult {
    const PIECES: [&str; 26] = [
        "$", "$", "$", "{", "}", "RF_A", "RF_B", "RF_A1", "_rf_x", "RF_C", "RF_Q", "A", "1", "_",
        "-", " ", "\n", "\\", "\u{e9}", "$RF_A", "${RF_B}", "${", "$$", "x", "%", "}$",
    ];
    let mut rng = Rng(0x9e37_79b9_7f4a_7c15);
    for case in 0..1500 {
        let mut template = Vec::new();
        for _ in 0..rng.below(14) {
            if let Some(piece) = rng.pick(&PIECES) {
                template.extend_from_slice(piece.as_bytes());
            }
            if rng.below(40) == 0 {
                template.push(0xff);
            }
        }
        let names: Vec<&str> = NAMES
            .iter()
            .copied()
            .filter(|_| rng.below(3) != 0)
            .collect();
        let (native, real) = both(&template, &names)?;
        if native != real {
            return Err(format!(
                "case {case}: {:?} over {names:?}: native {:?}, envsubst {:?}",
                String::from_utf8_lossy(&template),
                String::from_utf8_lossy(&native),
                String::from_utf8_lossy(&real)
            ));
        }
    }
    Ok(())
}
