pub fn echo_e(input: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(input.len() + 1);
    let mut i = 0;
    while let Some(&byte) = input.get(i) {
        i += 1;
        if byte != b'\\' {
            out.push(byte);
            continue;
        }
        let Some(&next) = input.get(i) else {
            out.push(b'\\');
            break;
        };
        i += 1;
        match next {
            b'\\' => out.push(b'\\'),
            b'a' => out.push(0x07),
            b'b' => out.push(0x08),
            b'c' => return out,
            b'e' | b'E' => out.push(0x1b),
            b'f' => out.push(0x0c),
            b'n' => out.push(b'\n'),
            b'r' => out.push(b'\r'),
            b't' => out.push(b'\t'),
            b'v' => out.push(0x0b),
            b'0' => {
                let (value, used) = digits(input.get(i..).unwrap_or(&[]), 8, 3);
                i += used;
                out.push(value.to_le_bytes()[0]);
            }
            b'x' => {
                let (value, used) = digits(input.get(i..).unwrap_or(&[]), 16, 2);
                if used == 0 {
                    out.extend_from_slice(b"\\x");
                } else {
                    i += used;
                    out.push(value.to_le_bytes()[0]);
                }
            }
            b'u' | b'U' => {
                let max = if next == b'u' { 4 } else { 8 };
                let (value, used) = digits(input.get(i..).unwrap_or(&[]), 16, max);
                match (used, char::from_u32(value)) {
                    (0, _) | (_, None) => {
                        out.push(b'\\');
                        out.push(next);
                    }
                    (_, Some(c)) => {
                        i += used;
                        let mut buf = [0u8; 4];
                        out.extend_from_slice(c.encode_utf8(&mut buf).as_bytes());
                    }
                }
            }
            other => {
                out.push(b'\\');
                out.push(other);
            }
        }
    }
    out.push(b'\n');
    out
}

fn digits(rest: &[u8], radix: u32, max: usize) -> (u32, usize) {
    let mut value: u32 = 0;
    let mut used = 0;
    for &b in rest.iter().take(max) {
        let Some(d) = char::from(b).to_digit(radix) else {
            break;
        };
        value = value.wrapping_mul(radix).wrapping_add(d);
        used += 1;
    }
    (value, used)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plain_text_gets_a_newline() {
        assert_eq!(echo_e(b"abc"), b"abc\n");
        assert_eq!(echo_e(b""), b"\n");
    }

    #[test]
    fn named_escapes() {
        assert_eq!(echo_e(b"a\\tb\\\\c\\nd"), b"a\tb\\c\nd\n");
        assert_eq!(
            echo_e(b"\\a\\b\\e\\E\\f\\r\\v"),
            b"\x07\x08\x1b\x1b\x0c\r\x0b\n"
        );
    }

    #[test]
    fn c_stops_output_and_the_newline() {
        assert_eq!(echo_e(b"ab\\cde"), b"ab");
    }

    #[test]
    fn octal_needs_a_leading_zero_and_takes_three_digits() {
        assert_eq!(echo_e(b"a\\0101b"), b"aAb\n");
        assert_eq!(echo_e(b"a\\101"), b"a\\101\n");
        assert_eq!(echo_e(b"a\\0"), b"a\0\n");
        assert_eq!(echo_e(b"a\\08"), b"a\x008\n");
        assert_eq!(echo_e(b"\\0377"), b"\xff\n");
        assert_eq!(echo_e(b"\\0777"), b"\xff\n");
    }

    #[test]
    fn hex_takes_one_or_two_digits() {
        assert_eq!(echo_e(b"\\x41b"), b"Ab\n");
        assert_eq!(echo_e(b"\\x4"), b"\x04\n");
        assert_eq!(echo_e(b"\\x414"), b"A4\n");
        assert_eq!(echo_e(b"\\xZ"), b"\\xZ\n");
    }

    #[test]
    fn unicode_escapes_are_utf8() {
        assert_eq!(echo_e(b"\\u0041"), b"A\n");
        assert_eq!(echo_e(b"\\u00e9"), "é\n".as_bytes());
        assert_eq!(echo_e(b"\\uZ"), b"\\uZ\n");
    }

    #[test]
    fn unknown_and_trailing_backslashes_stay() {
        assert_eq!(echo_e(b"a\\q"), b"a\\q\n");
        assert_eq!(echo_e(b"tail\\"), b"tail\\\n");
        assert_eq!(echo_e(b"\xff\xfe"), b"\xff\xfe\n");
    }
}
