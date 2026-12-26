//! The websockets the server is serving: how many are open, how many come
//! from other machines, and telling them all the server is stopping (#1135).
//!
//! Every websocket route takes a [`ConnGuard`] when it accepts a client and
//! holds it for as long as it serves the socket. The guard counts the
//! connection and, on drop, uncounts it, whichever way the handler ends
//! (a close, an error, a panic, the task being dropped). It also carries
//! the server's stop signal, which a handler waits on beside its other
//! work and answers with [`go_away`].

use axum::extract::ws::{CloseFrame, Message};
use axum::http::{Extensions, HeaderMap};
use futures::{Sink, SinkExt, Stream, StreamExt};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{watch, Notify};

/// Close code 1001, Going Away.
pub const GOING_AWAY: u16 = 1001;
/// The close reason clients can show or match on. Part of the contract
/// with the apps.
pub const SHUTTING_DOWN: &str = "server shutting down";
/// The close reason when the server restarts in place (#1307): a client
/// reconnects as after any dropped connection.
pub const RESTARTING: &str = "server restarting";

/// How long [`go_away`] waits to send its close frame, and again to hear
/// the client's answer, so a slow client never holds the server up.
pub const GO_AWAY_WAIT: Duration = Duration::from_millis(750);

/// The most a stop waits for the websockets to finish closing, once they
/// are told: [`go_away`]'s two waits and a little over, so that a client
/// that answers nothing is dropped by its own handler first.
pub const CLOSE_WAIT: Duration = Duration::from_secs(2);

/// Open websockets, and the signal that the server is stopping.
#[derive(Debug)]
pub struct Connections {
    open: AtomicUsize,
    remote: AtomicUsize,
    /// The close reason, once the server is stopping.
    stopping: watch::Sender<Option<&'static str>>,
    /// Woken each time a connection ends: [`Connections::wait_closed`].
    ended: Notify,
}

impl Default for Connections {
    fn default() -> Self {
        Self {
            open: AtomicUsize::new(0),
            remote: AtomicUsize::new(0),
            stopping: watch::channel(None).0,
            ended: Notify::new(),
        }
    }
}

impl Connections {
    /// Counts a connection until the returned guard is dropped. `remote`
    /// is [`is_remote`]'s answer for the request.
    pub fn open(self: &Arc<Self>, remote: bool) -> ConnGuard {
        self.open.fetch_add(1, Ordering::SeqCst);
        if remote {
            self.remote.fetch_add(1, Ordering::SeqCst);
        }
        ConnGuard {
            conns: self.clone(),
            remote,
            stop: self.stopping.subscribe(),
        }
    }

    /// Open websockets of any peer.
    pub fn open_count(&self) -> usize {
        self.open.load(Ordering::SeqCst)
    }

    /// Open websockets whose peer is not loopback: see [`is_remote`].
    pub fn remote_count(&self) -> usize {
        self.remote.load(Ordering::SeqCst)
    }

    /// Tells every open websocket, and any that opens later, to close
    /// with 1001 `server shutting down`.
    pub fn begin_shutdown(&self) {
        self.stopping.send_replace(Some(SHUTTING_DOWN));
    }

    /// [`Self::begin_shutdown`], with the reason `server restarting`.
    pub fn begin_restart(&self) {
        self.stopping.send_replace(Some(RESTARTING));
    }

    /// Resolves once no websocket is open, or after `limit`. A handler's
    /// close frame is written by its own task, so a process that exits
    /// before the handlers finish loses it: the stop waits here first.
    pub async fn wait_closed(&self, limit: Duration) {
        let _ = tokio::time::timeout(limit, async {
            loop {
                let ended = self.ended.notified();
                tokio::pin!(ended);
                // Registered before the count is read, so an end between
                // the two isn't missed.
                ended.as_mut().enable();
                if self.open_count() == 0 {
                    return;
                }
                ended.await;
            }
        })
        .await;
    }
}

/// One counted websocket; see the module docs.
#[derive(Debug)]
pub struct ConnGuard {
    conns: Arc<Connections>,
    remote: bool,
    stop: watch::Receiver<Option<&'static str>>,
}

impl ConnGuard {
    /// Resolves when the server begins to stop, with the close reason to
    /// give. Cancel-safe.
    pub async fn stopping(&mut self) -> &'static str {
        // The sender lives as long as `conns`, which the guard holds.
        match self.stop.wait_for(Option::is_some).await {
            Ok(reason) => reason.unwrap_or(SHUTTING_DOWN),
            Err(_) => SHUTTING_DOWN,
        }
    }
}

impl Drop for ConnGuard {
    fn drop(&mut self) {
        self.conns.open.fetch_sub(1, Ordering::SeqCst);
        if self.remote {
            self.conns.remote.fetch_sub(1, Ordering::SeqCst);
        }
        self.conns.ended.notify_waiters();
    }
}

/// Closes `socket` as the server stops: a 1001 close frame with `reason`
/// ([`SHUTTING_DOWN`] or [`RESTARTING`]), then a short wait for the client's own close, so the
/// frame isn't lost to a reset when the socket is dropped with data
/// unread. Each of the two waits lasts at most `wait`.
pub async fn go_away<S, E>(socket: &mut S, reason: &'static str, wait: Duration)
where
    S: Stream<Item = Result<Message, E>> + Sink<Message> + Unpin,
{
    let frame = Message::Close(Some(CloseFrame {
        code: GOING_AWAY,
        reason: reason.into(),
    }));
    if !matches!(
        tokio::time::timeout(wait, socket.send(frame)).await,
        Ok(Ok(()))
    ) {
        return;
    }
    let _ = tokio::time::timeout(wait, async {
        while let Some(Ok(msg)) = socket.next().await {
            if matches!(msg, Message::Close(_)) {
                break;
            }
        }
    })
    .await;
}

/// The peer address a websocket route extracts: the connection info the
/// server adds to each request, when it has any.
pub type Peer = Option<axum::Extension<axum::extract::ConnectInfo<SocketAddr>>>;

/// The address in a [`Peer`].
pub fn peer_addr(peer: Peer) -> Option<SocketAddr> {
    peer.map(|axum::Extension(axum::extract::ConnectInfo(addr))| addr)
}

/// Whether a request is from another machine. It is when:
///
/// - its peer address is not loopback (127.0.0.0/8, `::1`, or an
///   IPv4-mapped loopback address), or isn't known;
/// - it was let in by tailnet identity, which `tailscale serve` forwards
///   from a loopback address;
/// - it comes from loopback but carries a `Tailscale-User-Login` header,
///   whatever `[tailscale] allow` says: only `tailscale serve` sets it, so
///   the request was proxied from the tailnet, even for a login that isn't
///   allowed and was let in by the token;
/// - with `trust_xheaders`, the first hop of its `X-Forwarded-For` isn't
///   loopback (or isn't an address): a proxy on this machine forwarding a
///   client that isn't.
///
/// An SSH port forward connects from loopback with nothing to tell it
/// apart, so it counts as local. The count errs towards warning someone.
pub fn is_remote(
    peer: Option<SocketAddr>,
    tailnet_user: bool,
    headers: &HeaderMap,
    trust_xheaders: bool,
) -> bool {
    tailnet_user
        || peer.is_none_or(|p| !is_loopback(p.ip()))
        || headers.contains_key(crate::tailscale::USER_LOGIN)
        || (trust_xheaders && forwarded_from_elsewhere(headers))
}

fn is_loopback(ip: IpAddr) -> bool {
    ip.to_canonical().is_loopback()
}

/// Whether the first `X-Forwarded-For` hop (the original client) is not
/// loopback. An absent or empty header says nothing; one that isn't an
/// address, `unknown` for one, counts.
pub(crate) fn forwarded_from_elsewhere(headers: &HeaderMap) -> bool {
    let Some(first) = headers
        .get_all("x-forwarded-for")
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(','))
        .map(str::trim)
        .find(|h| !h.is_empty())
    else {
        return false;
    };
    let ip = first
        .parse::<IpAddr>()
        .ok()
        .or_else(|| first.parse::<SocketAddr>().ok().map(|a| a.ip()))
        .or_else(|| {
            first
                .trim_start_matches('[')
                .trim_end_matches(']')
                .parse::<IpAddr>()
                .ok()
        });
    ip.is_none_or(|ip| !is_loopback(ip))
}

/// [`is_remote`] for a request's extensions and headers, as the proxy
/// route has them.
pub fn request_is_remote(ext: &Extensions, headers: &HeaderMap, trust_xheaders: bool) -> bool {
    let peer = ext
        .get::<axum::extract::ConnectInfo<SocketAddr>>()
        .map(|axum::extract::ConnectInfo(p)| *p);
    is_remote(
        peer,
        ext.get::<crate::auth::TailnetUser>().is_some(),
        headers,
        trust_xheaders,
    )
}

/// What `ganymede serve` prints to stderr when it restarts in place:
/// `ended` are the kernels that can't be kept.
pub fn restarting_message(connections: usize, kept: usize, ended: usize) -> String {
    let count = |n: usize, one: &str| format!("{n} {one}{}", if n == 1 { "" } else { "s" });
    let mut parts = vec![format!("keeping {}", count(kept, "kernel"))];
    if ended > 0 {
        parts.push(format!(
            "ending {} that can't be kept",
            count(ended, "kernel")
        ));
    }
    if connections > 0 {
        parts.push(format!(
            "closing {}",
            count(connections, "client connection")
        ));
    }
    format!("Restarting: {}.", parts.join(", "))
}

/// What `ganymede serve` prints to stderr when it is stopped.
pub fn stopping_message(connections: usize, kernels: usize) -> String {
    fn count(n: usize, one: &str, many: &str) -> Option<String> {
        match n {
            0 => None,
            1 => Some(format!("1 {one}")),
            n => Some(format!("{n} {many}")),
        }
    }
    let parts: Vec<String> = [
        count(connections, "client connection", "client connections"),
        count(kernels, "kernel", "kernels"),
    ]
    .into_iter()
    .flatten()
    .collect();
    if parts.is_empty() {
        "Stopping.".to_string()
    } else {
        format!("Stopping: ending {}.", parts.join(" and "))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn peer(s: &str) -> Option<SocketAddr> {
        Some(s.parse().unwrap())
    }

    fn hdrs(pairs: &[(&str, &str)]) -> HeaderMap {
        let mut h = HeaderMap::new();
        for (k, v) in pairs {
            h.append(
                axum::http::HeaderName::from_bytes(k.as_bytes()).unwrap(),
                v.parse().unwrap(),
            );
        }
        h
    }

    #[test]
    fn loopback_and_remote_peers() {
        let none = HeaderMap::new();
        let cases: &[(Option<SocketAddr>, bool, bool)] = &[
            (peer("127.0.0.1:1"), false, false),
            (peer("127.9.9.9:1"), false, false),
            (peer("[::1]:1"), false, false),
            (peer("[::ffff:127.0.0.1]:1"), false, false),
            (peer("10.0.0.5:1"), false, true),
            (peer("192.168.1.2:1"), false, true),
            (peer("100.64.0.9:1"), false, true),
            (peer("[fd7a:115c:a1e0::1]:1"), false, true),
            (peer("[::ffff:10.0.0.5]:1"), false, true),
            (peer("[::]:1"), false, true),
            (peer("0.0.0.0:1"), false, true),
            // Unknown peer: remote.
            (None, false, true),
            // `tailscale serve` forwards from loopback with an identity.
            (peer("127.0.0.1:1"), true, true),
        ];
        for (p, tailnet, want) in cases {
            for trust in [false, true] {
                assert_eq!(
                    is_remote(*p, *tailnet, &none, trust),
                    *want,
                    "{p:?} tailnet={tailnet} trust={trust}"
                );
            }
        }
    }

    #[test]
    fn proxied_requests_from_loopback_are_remote() {
        let lo = peer("127.0.0.1:1");
        // (headers, trust_xheaders, remote)
        type Case<'a> = (&'a [(&'a str, &'a str)], bool, bool);
        let cases: &[Case] = &[
            // `tailscale serve` header, with or without an allowed login
            // or trust_xheaders.
            (&[("Tailscale-User-Login", "a@example.com")], false, true),
            (&[("Tailscale-User-Login", "a@example.com")], true, true),
            (&[("Tailscale-User-Login", "")], false, true),
            // X-Forwarded-For counts only with trust_xheaders.
            (&[("X-Forwarded-For", "203.0.113.7")], false, false),
            (&[("X-Forwarded-For", "203.0.113.7")], true, true),
            (&[("X-Forwarded-For", "203.0.113.7, 127.0.0.1")], true, true),
            (&[("X-Forwarded-For", "[2001:db8::1]:443")], true, true),
            (&[("X-Forwarded-For", "2001:db8::1")], true, true),
            (&[("X-Forwarded-For", "unknown")], true, true),
            // The first hop decides: a loopback client behind a proxy.
            (
                &[("X-Forwarded-For", "127.0.0.1, 203.0.113.7")],
                true,
                false,
            ),
            (&[("X-Forwarded-For", "::1")], true, false),
            (&[("X-Forwarded-For", "[::1]:5")], true, false),
            (&[("X-Forwarded-For", "::ffff:127.0.0.1")], true, false),
            // Several header lines: the first line's first hop.
            (
                &[
                    ("X-Forwarded-For", "127.0.0.1"),
                    ("X-Forwarded-For", "9.9.9.9"),
                ],
                true,
                false,
            ),
            // Empty or absent says nothing.
            (&[("X-Forwarded-For", "")], true, false),
            (&[("X-Real-Ip", "203.0.113.7")], true, false),
            (&[], true, false),
        ];
        for (pairs, trust, want) in cases {
            assert_eq!(
                is_remote(lo, false, &hdrs(pairs), *trust),
                *want,
                "{pairs:?} trust={trust}"
            );
        }
        // A remote peer stays remote whatever the headers say.
        assert!(is_remote(
            peer("10.0.0.5:1"),
            false,
            &hdrs(&[("X-Forwarded-For", "127.0.0.1")]),
            true
        ));
    }

    /// A socket that takes what it is sent and never says anything, or
    /// (`stuck`) never takes it.
    struct Silent {
        stuck: bool,
        sent: Vec<Message>,
    }

    impl Stream for Silent {
        type Item = Result<Message, ()>;
        fn poll_next(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Option<Self::Item>> {
            std::task::Poll::Pending
        }
    }

    impl Sink<Message> for Silent {
        type Error = ();
        fn poll_ready(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Result<(), ()>> {
            if self.stuck {
                std::task::Poll::Pending
            } else {
                std::task::Poll::Ready(Ok(()))
            }
        }
        fn start_send(mut self: std::pin::Pin<&mut Self>, m: Message) -> Result<(), ()> {
            self.sent.push(m);
            Ok(())
        }
        fn poll_flush(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Result<(), ()>> {
            std::task::Poll::Ready(Ok(()))
        }
        fn poll_close(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Result<(), ()>> {
            std::task::Poll::Ready(Ok(()))
        }
    }

    #[tokio::test]
    async fn go_away_sends_1001_and_gives_up_on_a_silent_or_stuck_client() {
        let wait = Duration::from_millis(100);
        // Silent: the close is sent, and the wait for the client's own
        // ends at `wait`.
        let mut silent = Silent {
            stuck: false,
            sent: vec![],
        };
        let start = std::time::Instant::now();
        tokio::time::timeout(
            Duration::from_secs(5),
            go_away(&mut silent, SHUTTING_DOWN, wait),
        )
        .await
        .expect("bounded");
        assert!(start.elapsed() >= wait);
        assert_eq!(
            silent.sent,
            vec![Message::Close(Some(CloseFrame {
                code: 1001,
                reason: "server shutting down".into()
            }))]
        );
        // Stuck: the send itself is given up on.
        let mut stuck = Silent {
            stuck: true,
            sent: vec![],
        };
        tokio::time::timeout(
            Duration::from_secs(5),
            go_away(&mut stuck, SHUTTING_DOWN, wait),
        )
        .await
        .expect("bounded");
        assert!(stuck.sent.is_empty());
    }

    #[tokio::test]
    async fn wait_closed_returns_when_the_last_guard_drops_or_at_the_limit() {
        let conns = Arc::new(Connections::default());
        // Nothing open: at once.
        tokio::time::timeout(
            Duration::from_secs(5),
            conns.wait_closed(Duration::from_secs(60)),
        )
        .await
        .expect("returns at once with nothing open");
        let a = conns.open(false);
        let b = conns.open(true);
        let waiter = tokio::spawn({
            let conns = conns.clone();
            async move { conns.wait_closed(Duration::from_secs(60)).await }
        });
        tokio::time::sleep(Duration::from_millis(50)).await;
        drop(a);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(!waiter.is_finished(), "one is still open");
        drop(b);
        tokio::time::timeout(Duration::from_secs(5), waiter)
            .await
            .expect("woken by the last drop")
            .unwrap();
        // One that never closes: the limit.
        let _held = conns.open(false);
        let start = std::time::Instant::now();
        conns.wait_closed(Duration::from_millis(100)).await;
        assert!(start.elapsed() >= Duration::from_millis(100));
        assert!(start.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn a_guard_counts_until_dropped_on_every_path() {
        let conns = Arc::new(Connections::default());
        let a = conns.open(false);
        let b = conns.open(true);
        let c = conns.open(true);
        assert_eq!((conns.open_count(), conns.remote_count()), (3, 2));
        drop(a);
        assert_eq!((conns.open_count(), conns.remote_count()), (2, 2));
        drop(b);
        assert_eq!((conns.open_count(), conns.remote_count()), (1, 1));
        // A task that panics, and one that is aborted while waiting, both
        // drop their guard.
        let panicking = {
            let g = conns.open(true);
            tokio::runtime::Builder::new_current_thread()
                .build()
                .unwrap()
                .block_on(async move {
                    tokio::spawn(async move {
                        let _g = g;
                        panic!("handler failed");
                    })
                    .await
                    .unwrap_err()
                })
        };
        assert!(panicking.is_panic());
        assert_eq!((conns.open_count(), conns.remote_count()), (1, 1));
        drop(c);
        assert_eq!((conns.open_count(), conns.remote_count()), (0, 0));
    }

    #[tokio::test]
    async fn an_aborted_task_uncounts_its_connection() {
        let conns = Arc::new(Connections::default());
        let g = conns.open(true);
        let task = tokio::spawn(async move {
            let _g = g;
            std::future::pending::<()>().await;
        });
        tokio::task::yield_now().await;
        assert_eq!(conns.remote_count(), 1);
        task.abort();
        let _ = task.await;
        assert_eq!((conns.open_count(), conns.remote_count()), (0, 0));
    }

    #[tokio::test]
    async fn shutdown_reaches_open_and_later_guards() {
        let conns = Arc::new(Connections::default());
        let mut early = conns.open(false);
        let waiting = tokio::time::timeout(Duration::from_millis(50), early.stopping()).await;
        assert!(waiting.is_err(), "not stopping yet");
        conns.begin_shutdown();
        tokio::time::timeout(Duration::from_secs(5), early.stopping())
            .await
            .expect("open guard told");
        let mut late = conns.open(false);
        tokio::time::timeout(Duration::from_secs(5), late.stopping())
            .await
            .expect("a guard opened after shutdown began is told at once");
    }

    #[tokio::test]
    async fn a_restart_gives_its_own_reason() {
        let conns = Arc::new(Connections::default());
        let mut guard = conns.open(false);
        conns.begin_restart();
        assert_eq!(guard.stopping().await, "server restarting");
        assert_eq!(restarting_message(0, 1, 0), "Restarting: keeping 1 kernel.");
        assert_eq!(
            restarting_message(2, 0, 1),
            "Restarting: keeping 0 kernels, ending 1 kernel that can't be kept, \
             closing 2 client connections."
        );
    }

    #[test]
    fn stopping_message_text() {
        assert_eq!(stopping_message(0, 0), "Stopping.");
        assert_eq!(
            stopping_message(3, 2),
            "Stopping: ending 3 client connections and 2 kernels."
        );
        assert_eq!(
            stopping_message(1, 1),
            "Stopping: ending 1 client connection and 1 kernel."
        );
        assert_eq!(stopping_message(0, 2), "Stopping: ending 2 kernels.");
        assert_eq!(
            stopping_message(4, 0),
            "Stopping: ending 4 client connections."
        );
    }
}
