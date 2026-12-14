//! Best-effort diagnostics must never interrupt a commit, rollback, or cleanup.

use std::{
    fmt,
    io::{self, Write},
};

pub(super) fn stderr(message: fmt::Arguments<'_>) {
    write_line(&mut io::stderr().lock(), message);
}

fn write_line(output: &mut impl Write, message: fmt::Arguments<'_>) {
    let _ = writeln!(output, "{message}").and_then(|()| output.flush());
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn diagnostics_preserve_format_and_ignore_write_and_flush_failures() {
        let mut captured = Vec::new();
        write_line(
            &mut captured,
            format_args!("stage {} {:.3}s", "commit", 0.25),
        );
        assert_eq!(captured, b"stage commit 0.250s\n");

        struct Broken {
            fail_write: bool,
            flushes: usize,
        }
        impl Write for Broken {
            fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
                if self.fail_write {
                    Err(io::ErrorKind::BrokenPipe.into())
                } else {
                    Ok(bytes.len())
                }
            }

            fn flush(&mut self) -> io::Result<()> {
                self.flushes += 1;
                Err(io::ErrorKind::BrokenPipe.into())
            }
        }
        for fail_write in [true, false] {
            let mut broken = Broken {
                fail_write,
                flushes: 0,
            };
            write_line(&mut broken, format_args!("transaction completed"));
            assert_eq!(broken.flushes, usize::from(!fail_write));
        }
    }
}
