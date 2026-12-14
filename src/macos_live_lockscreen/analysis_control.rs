//! An opt-in, single-command pipe for bounded work on unpublished media.
//! EOF may cancel a preparation, but cannot interrupt an admitted transaction.
use super::protocol::{self, ErrorCode};
use std::sync::atomic::{AtomicU8, Ordering};

const IDLE: u8 = 0;
const PREPARING: u8 = 1;
const CANCELLED: u8 = 2;
const COMMITTING: u8 = 3;

struct Gate(AtomicU8);
static CONTROL: Gate = Gate(AtomicU8::new(IDLE));

impl Gate {
    fn cancel(&self) {
        let _ = self
            .0
            .compare_exchange(PREPARING, CANCELLED, Ordering::AcqRel, Ordering::Acquire);
    }
    fn seal(&self) -> anyhow::Result<()> {
        let _ = self
            .0
            .compare_exchange(PREPARING, COMMITTING, Ordering::AcqRel, Ordering::Acquire);
        self.checkpoint()
    }
    fn checkpoint(&self) -> anyhow::Result<()> {
        if self.0.load(Ordering::Acquire) == CANCELLED {
            return Err(protocol::failure(
                ErrorCode::Cancelled,
                "Video preparation cancelled",
            ));
        }
        Ok(())
    }
}

pub fn listen(analysis: bool) -> std::io::Result<()> {
    use std::io::Read;
    let name = if analysis {
        "PHONTO_ANALYSIS_CONTROL"
    } else {
        "PHONTO_PREPARATION_CONTROL"
    };
    if std::env::var_os(name).as_deref() == Some(std::ffi::OsStr::new("stdin-v1")) {
        CONTROL.0.store(PREPARING, Ordering::Release);
        std::thread::Builder::new()
            .name("media-control".into())
            .spawn(|| {
                let _ = std::io::stdin().read(&mut [0_u8]);
                CONTROL.cancel();
            })?;
    }
    Ok(())
}

pub(super) fn checkpoint() -> anyhow::Result<()> {
    CONTROL.checkpoint()
}
pub(super) fn seal() -> anyhow::Result<()> {
    CONTROL.seal()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cancellation_and_commit_are_mutually_exclusive() {
        let gate = Gate(AtomicU8::new(PREPARING));
        gate.cancel();
        let e = gate.seal().unwrap_err();
        assert_eq!(protocol::code(&e), "cancelled");
        assert!(gate.checkpoint().is_err());
        let committed = Gate(AtomicU8::new(PREPARING));
        committed.seal().unwrap();
        committed.cancel();
        committed.checkpoint().unwrap();
        assert_eq!(committed.0.load(Ordering::Acquire), COMMITTING);
    }
}
