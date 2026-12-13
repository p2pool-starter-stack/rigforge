mod common;

use std::path::PathBuf;

use common::{TestResult, Vars, lookup_in, run_envsubst};
use rigforge_core::unit::{UNITS, render_unit, unit_variables};

fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn read(path: &PathBuf) -> Result<Vec<u8>, String> {
    std::fs::read(path).map_err(|e| format!("{}: {e}", path.display()))
}

fn format_of(names: &[&str]) -> String {
    names
        .iter()
        .map(|n| format!("${n}"))
        .collect::<Vec<_>>()
        .join(" ")
}

fn invocations() -> Result<Vec<(String, Vec<String>)>, String> {
    let script = read(&root().join("rigforge.sh"))?;
    let text = String::from_utf8_lossy(&script).replace("\\\n", " ");
    let mut found = Vec::new();
    let mut rest = text.as_str();
    while let Some(at) = rest.find("envsubst '") {
        let tail = rest.get(at + "envsubst '".len()..).unwrap_or_default();
        let close = tail.find('\'').ok_or("unterminated envsubst format")?;
        let names: Vec<String> = tail
            .get(..close)
            .unwrap_or_default()
            .split_whitespace()
            .map(|n| n.trim_start_matches('$').to_string())
            .collect();
        let after = tail.get(close..).unwrap_or_default();
        let from = after
            .find("systemd/")
            .ok_or("envsubst without a template")?;
        let name_tail = after.get(from + "systemd/".len()..).unwrap_or_default();
        let end = name_tail
            .find(".template")
            .ok_or("template without a suffix")?;
        let template = format!("{}.template", name_tail.get(..end).unwrap_or_default());
        found.push((template, names));
        rest = tail;
    }
    Ok(found)
}

fn sorted(names: &[&str]) -> Vec<String> {
    let mut list: Vec<String> = names.iter().map(|n| (*n).to_string()).collect();
    list.sort();
    list
}

#[test]
fn the_table_names_every_template_and_only_those() -> TestResult {
    let dir = root().join("systemd");
    let mut on_disk: Vec<String> = std::fs::read_dir(&dir)
        .map_err(|e| format!("{}: {e}", dir.display()))?
        .filter_map(|entry| entry.ok())
        .filter_map(|entry| entry.file_name().into_string().ok())
        .filter(|name| name.ends_with(".template"))
        .collect();
    on_disk.sort();
    let mut in_table: Vec<String> = UNITS.iter().map(|(name, _)| (*name).to_string()).collect();
    in_table.sort();
    if on_disk != in_table {
        return Err(format!(
            "systemd/ has {on_disk:?}, the table has {in_table:?}"
        ));
    }
    Ok(())
}

#[test]
fn the_table_matches_what_rigforge_sh_substitutes() -> TestResult {
    let found = invocations()?;
    if found.len() < 10 {
        return Err(format!(
            "only {} envsubst calls found in rigforge.sh",
            found.len()
        ));
    }
    let mut seen = Vec::new();
    for (template, names) in &found {
        let table = unit_variables(template).ok_or(format!("{template} is not in the table"))?;
        let mut script = names.clone();
        script.sort();
        if script != sorted(table) {
            return Err(format!(
                "{template}: rigforge.sh lists {script:?}, the table {table:?}"
            ));
        }
        seen.push(template.clone());
    }
    for (name, variables) in UNITS {
        if !variables.is_empty() && !seen.iter().any(|s| s == name) {
            return Err(format!(
                "{name} has variables but rigforge.sh never substitutes it"
            ));
        }
        if variables.is_empty() && seen.iter().any(|s| s == name) {
            return Err(format!(
                "{name} is substituted by rigforge.sh but has no variables"
            ));
        }
    }
    Ok(())
}

fn scenario_values(names: &[&str], scenario: usize) -> Vec<(String, Option<Vec<u8>>)> {
    names
        .iter()
        .enumerate()
        .map(|(index, name)| {
            let value = match scenario {
                0 => Some(
                    format!("/srv/{name} v1 $HOME ${{CREDENTIALS_DIRECTORY}} %h \\").into_bytes(),
                ),
                1 => None,
                2 => Some(Vec::new()),
                _ if index % 2 == 0 => Some(name.as_bytes().to_vec()),
                _ => None,
            };
            ((*name).to_string(), value)
        })
        .collect()
}

#[test]
fn every_template_renders_as_envsubst_does() -> TestResult {
    let dir = root().join("systemd");
    for (name, variables) in UNITS {
        let text = read(&dir.join(name))?;
        for scenario in 0..4 {
            let values = scenario_values(variables, scenario);
            let vars: Vec<(&str, Option<&[u8]>)> = values
                .iter()
                .map(|(n, v)| (n.as_str(), v.as_deref()))
                .collect();
            let vars: &Vars = &vars;
            let real = run_envsubst(&format_of(variables), &text, vars)?;
            let native = render_unit(name, &text, lookup_in(vars))
                .ok_or(format!("{name}: no variable set"))?;
            if native != real {
                return Err(format!(
                    "{name} scenario {scenario}: native output differs from envsubst"
                ));
            }
            if scenario == 0 && !variables.is_empty() && native == text {
                return Err(format!("{name}: nothing was substituted"));
            }
        }
    }
    Ok(())
}

#[test]
fn a_file_that_is_not_a_template_has_no_variable_set() -> TestResult {
    let none: &Vars = &[];
    if render_unit("xmrig.service", b"$BUILD_DIR", lookup_in(none)).is_some() {
        return Err("rendered a name that is not in the table".to_string());
    }
    if unit_variables("../xmrig.service.template").is_some() {
        return Err("matched a path".to_string());
    }
    Ok(())
}
