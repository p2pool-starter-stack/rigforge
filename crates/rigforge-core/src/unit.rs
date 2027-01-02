const fn is_start(byte: u8) -> bool {
    byte.is_ascii_alphabetic() || byte == b'_'
}

const fn is_continue(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_'
}

pub const UNITS: [(&str, &[&str]); 20] = [
    (
        "rigforge-api-refresh.service.template",
        &["RIGFORGE_OPERATOR", "SCRIPT_DIR"],
    ),
    ("rigforge-api-refresh.timer.template", &[]),
    (
        "rigforge-api.service.template",
        &["API_BIND", "API_PORT", "SCRIPT_DIR", "RIGFORGE_STATE"],
    ),
    (
        "rigforge-autotune.service.template",
        &[
            "SERVICE_NAME",
            "RIGFORGE_OPERATOR",
            "RIGFORGE_APPLIANCE",
            "SCRIPT_DIR",
            "AUTOTUNE_TARGET",
        ],
    ),
    ("rigforge-autotune.timer.template", &["AUTOTUNE_ONCALENDAR"]),
    ("rigforge-control-apply.path.template", &[]),
    (
        "rigforge-control-apply.service.template",
        &["RIGFORGE_OPERATOR", "RIGFORGE_APPLIANCE", "SCRIPT_DIR"],
    ),
    ("rigforge-control-restart.path.template", &[]),
    (
        "rigforge-control-restart.service.template",
        &[
            "RIGFORGE_OPERATOR",
            "RIGFORGE_APPLIANCE",
            "SCRIPT_DIR",
            "SYSTEMD_DIR",
        ],
    ),
    ("rigforge-control-update.path.template", &[]),
    (
        "rigforge-control-update.service.template",
        &[
            "RIGFORGE_OPERATOR",
            "RIGFORGE_APPLIANCE",
            "SCRIPT_DIR",
            "SYSTEMD_DIR",
        ],
    ),
    ("rigforge-control-update-check.path.template", &[]),
    (
        "rigforge-control-update-check.service.template",
        &[
            "RIGFORGE_OPERATOR",
            "RIGFORGE_APPLIANCE",
            "SCRIPT_DIR",
            "SYSTEMD_DIR",
        ],
    ),
    ("rigforge-control-upgrade.path.template", &[]),
    (
        "rigforge-control-upgrade.service.template",
        &["RIGFORGE_OPERATOR", "RIGFORGE_APPLIANCE", "SCRIPT_DIR"],
    ),
    (
        "rigforge-control.service.template",
        &[
            "CONTROL_BIND",
            "CONTROL_PORT",
            "SCRIPT_DIR",
            "RIGFORGE_STATE",
            "API_PORT",
            "SYSTEMD_DIR",
            "NFT_PATH",
            "RIGFORGE_APPLIANCE",
            "RIGFORGE_VERSION",
        ],
    ),
    (
        "rigforge-log-ring.service.template",
        &["SCRIPT_DIR", "LOG_RING_ARGS"],
    ),
    (
        "rigforge-watchdog.service.template",
        &["SERVICE_NAME", "RIGFORGE_OPERATOR", "SCRIPT_DIR"],
    ),
    (
        "rigforge-watchdog.timer.template",
        &["WATCHDOG_INTERVAL_MIN"],
    ),
    (
        "xmrig.service.template",
        &[
            "BUILD_DIR",
            "CPUPOWER_PATH",
            "WORKER_ROOT",
            "SYSTEMD_DIR",
            "NFT_PATH",
            "MINER_USER_EFFECTIVE",
            "MSR_APPLY_LINE",
        ],
    ),
];

pub fn unit_variables(template: &str) -> Option<&'static [&'static str]> {
    UNITS
        .iter()
        .find(|(name, _)| *name == template)
        .map(|(_, variables)| *variables)
}

fn reference(after: &[u8]) -> Option<(&str, usize)> {
    let (braced, body) = match after.split_first() {
        Some((b'{', tail)) => (true, tail),
        _ => (false, after),
    };
    body.first().copied().filter(|&byte| is_start(byte))?;
    let tail = body.get(1..)?;
    let len = 1 + tail.iter().take_while(|&&byte| is_continue(byte)).count();
    let name = std::str::from_utf8(body.get(..len)?).ok()?;
    if braced {
        let closer = body.get(len).copied();
        if closer != Some(b'}') {
            return None;
        }
        Some((name, len + 2))
    } else {
        Some((name, len))
    }
}

pub fn render<F>(template: &[u8], variables: &[&str], lookup: F) -> Vec<u8>
where
    F: Fn(&str) -> Option<Vec<u8>>,
{
    let mut out = Vec::with_capacity(template.len());
    let mut rest = template;
    while let Some(at) = rest.iter().position(|&byte| byte == b'$') {
        let (before, from) = rest.split_at(at);
        out.extend_from_slice(before);
        let after = from.get(1..).unwrap_or_default();
        match reference(after) {
            Some((name, used)) if variables.contains(&name) => {
                out.extend_from_slice(&lookup(name).unwrap_or_default());
                rest = after.get(used..).unwrap_or_default();
            }
            _ => {
                out.push(b'$');
                rest = after;
            }
        }
    }
    out.extend_from_slice(rest);
    out
}

pub fn render_unit<F>(template: &str, text: &[u8], lookup: F) -> Option<Vec<u8>>
where
    F: Fn(&str) -> Option<Vec<u8>>,
{
    unit_variables(template).map(|variables| render(text, variables, lookup))
}
