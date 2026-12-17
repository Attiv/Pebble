//! Treat IDLE as an attention hint, not as proof of a new message. The first
//! observation of a legacy cursor seeds INBOX silently; no historical replay.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Arrival {
    pub(super) validity: u32,
    accepted: u32,
    pending: u32,
}

impl Arrival {
    pub(super) fn decode(raw: Option<&str>) -> Option<Self> {
        let mut p = raw?.strip_prefix("imap-arrival-v1:")?.split(':');
        let validity = p.next()?.parse().ok()?;
        let accepted = p.next()?.parse().ok()?;
        let pending = p.next()?.parse().ok()?;
        (validity > 0 && (pending == 0 || pending > accepted) && p.next().is_none())
            .then_some(Self { validity, accepted, pending })
    }
    pub(super) fn encode(self) -> String {
        format!("imap-arrival-v1:{}:{}:{}", self.validity, self.accepted, self.pending)
    }
    pub(super) fn observe(old: Option<Self>, validity: u32, highest: u32, first: bool) -> Self {
        let Some(mut s) = old.filter(|s| s.validity == validity) else {
            return Self {validity, accepted:highest, pending:0};
        };
        if first && s.pending == 0 {
            // The process was offline. Do not replay a backlog or UID deletions.
            s.accepted = s.accepted.max(highest);
        } else if highest > s.accepted {
            // One newest pending signal per mailbox, even after a failed attempt.
            s.pending = s.pending.max(highest);
        }
        s
    }
    pub(super) fn pending(self) -> Option<u32> { (self.pending > self.accepted).then_some(self.pending) }
    pub(super) fn delivered(self) -> Self {
        Self {accepted:self.accepted.max(self.pending),pending:0,..self}
    }
}
#[cfg(test)] mod tests {
    use super::Arrival as A;
    #[test] fn first_and_legacy_cursors_never_replay() {
        for raw in [None,Some("81"),Some("imap-arrival-v1:0:0:1"),Some("imap-arrival-v1:4:9:1")] {
            assert_eq!(A::observe(A::decode(raw),17,100,true).pending(),None);
        }
    }
    #[test] fn flag_updates_deletes_and_repeat_idle_do_not_push() {
        let mut s=A::observe(None,17,100,true);
        for uid in [100,100,99,100,52]{s=A::observe(Some(s),17,uid,false);assert_eq!(s.pending(),None);}
        s=A::observe(Some(s),17,101,false);assert_eq!(s.pending(),Some(101));
        s=s.delivered();
        for _ in 0..100 {s=A::observe(Some(s),17,101,false);assert_eq!(s.pending(),None);}
    }
    #[test] fn one_failed_arrival_survives_restart_and_coalesces_newer_arrivals() {
        let start=A::observe(None,3,8,true);let pending=A::observe(Some(start),3,9,false);
        let reopened=A::decode(Some(&pending.encode()));
        assert_eq!(A::observe(reopened,3,9,true).pending(),Some(9));
        let latest=A::observe(reopened,3,12,true);assert_eq!(latest.pending(),Some(12));
        let done=A::decode(Some(&latest.delivered().encode()));
        assert_eq!(A::observe(done,3,12,true).pending(),None);
        assert_eq!(A::observe(done,3,15,true).pending(),None);
    }
    #[test] fn changing_mailbox_generation_never_replays() {
        let pending=A::observe(Some(A::observe(None,3,10,true)),3,12,false);
        assert_eq!(A::observe(Some(pending),4,500,false).pending(),None);
    }
}
