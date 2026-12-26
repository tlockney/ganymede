//! `ganymede restart`: ask a running `ganymede serve` to restart in place
//! (#1307) and wait for it to be back.

use crate::attach::{self, ListedServer};
use anyhow::{bail, Context, Result};
use clap::Args;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::Path;
use std::process::ExitCode;
use std::time::{Duration, Instant};

/// How long the request may take: the server checks the new program before
/// it answers.
const ASK_LIMIT: Duration = Duration::from_secs(30);

/// How long the server has to be back.
const BACK_LIMIT: Duration = Duration::from_secs(60);

#[derive(Args)]
pub struct RestartArgs {
    /// The server's process id, when several are running.
    #[arg(long)]
    pid: Option<u32>,
    /// Restart although some kernels can't be kept (on a gateway or a
    /// kernel provider), ending them.
    #[arg(long)]
    end_kernels: bool,
}

pub fn run(args: RestartArgs) -> Result<ExitCode> {
    let runtime_dir = ganymede_engine::host::kernelspec::jupyter_runtime_dir();
    let server = choose(attach::running_servers(&runtime_dir), args.pid)?;
    restart(&runtime_dir, &server, args.end_kernels)?;
    Ok(ExitCode::SUCCESS)
}

fn listed(servers: &[ListedServer]) -> String {
    servers
        .iter()
        .map(|s| format!("\n  pid {}  {}  {}", s.pid, s.url, s.serves))
        .collect()
}

/// The one server to restart.
fn choose(servers: Vec<ListedServer>, pid: Option<u32>) -> Result<ListedServer> {
    const CANT: &str = "can't restart in place (only `ganymede serve` on Linux and macOS can, \
                        from a version that has this command)";
    if let Some(pid) = pid {
        let Some(server) = servers.into_iter().find(|s| s.pid == pid) else {
            bail!("no running Ganymede server with pid {pid}");
        };
        if !server.restart_in_place {
            bail!("the server with pid {pid} {CANT}");
        }
        return Ok(server);
    }
    let (mut can, cannot): (Vec<_>, Vec<_>) = servers.into_iter().partition(|s| s.restart_in_place);
    match can.len() {
        1 => Ok(can.remove(0)),
        0 if cannot.is_empty() => bail!("no running Ganymede server found"),
        0 => bail!("the running Ganymede servers {CANT}:{}", listed(&cannot)),
        _ => bail!(
            "several Ganymede servers are running; pass --pid:{}",
            listed(&can)
        ),
    }
}

struct Api {
    agent: ureq::Agent,
    url: String,
    token: Option<String>,
}

impl Api {
    fn new(server: &ListedServer, limit: Duration) -> Self {
        let agent = ureq::Agent::config_builder()
            .http_status_as_error(false)
            .proxy(None)
            .max_redirects(0)
            .timeout_global(Some(limit))
            .build()
            .into();
        Api {
            agent,
            url: server.url.clone(),
            token: server.token.clone(),
        }
    }

    /// The status and JSON body of a request.
    fn get(&self, path: &str) -> Result<(u16, Value)> {
        let mut request = self.agent.get(format!("{}{path}", self.url));
        if let Some(token) = &self.token {
            request = request.header("Authorization", format!("token {token}"));
        }
        read(request.call()?)
    }

    fn post(&self, path: &str, body: &Value) -> Result<(u16, Value)> {
        let mut request = self.agent.post(format!("{}{path}", self.url));
        request = match &self.token {
            Some(token) => request.header("Authorization", format!("token {token}")),
            // With auth off a change still needs the XSRF cookie and the
            // same value in a header, which only shows the caller isn't a
            // page of another site.
            None => {
                let xsrf = uuid::Uuid::new_v4().simple().to_string();
                request
                    .header("Cookie", format!("_xsrf={xsrf}"))
                    .header("X-XSRFToken", xsrf)
            }
        };
        read(request.send_json(body)?)
    }

    /// The array at `path`, or none when it can't be had: only names come
    /// from it.
    fn list(&self, path: &str) -> Vec<Value> {
        match self.get(path) {
            Ok((200, Value::Array(a))) => a,
            _ => Vec::new(),
        }
    }
}

fn read(mut response: ureq::http::Response<ureq::Body>) -> Result<(u16, Value)> {
    let status = response.status().as_u16();
    let body = response.body_mut().read_json().unwrap_or(Value::Null);
    Ok((status, body))
}

/// What to call each kernel: its kernelspec's name, and its notebook.
fn names(api: &Api) -> HashMap<String, String> {
    let mut names: HashMap<String, String> = api
        .list("api/kernels")
        .iter()
        .filter_map(|k| Some((k["id"].as_str()?.into(), k["name"].as_str()?.into())))
        .collect();
    for session in api.list("api/sessions") {
        let (Some(id), Some(path)) = (session["kernel"]["id"].as_str(), session["path"].as_str())
        else {
            continue;
        };
        if let Some(name) = names.get_mut(id) {
            *name = format!("{name}, {path}");
        }
    }
    names
}

fn ids(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default()
}

/// A refusal's message, with the kernels it names.
fn refusal(status: u16, body: &Value, names: &HashMap<String, String>) -> String {
    let mut said = match body["message"].as_str() {
        Some(message) => message.to_string(),
        None => format!("the server answered {status}"),
    };
    for id in ids(&body["kernels"]) {
        match names.get(&id) {
            Some(name) => said.push_str(&format!("\n  {name} ({id})")),
            None => said.push_str(&format!("\n  {id}")),
        }
    }
    if body["reason"] == "would_end" {
        said.push_str("\nRun `ganymede restart --end-kernels` to end them.");
    }
    said
}

fn count(n: usize) -> String {
    format!("{n} kernel{}", if n == 1 { "" } else { "s" })
}

/// The address of the server with `pid`, when its info file is a newer
/// start's than `started` and the address is not on loopback.
fn moved(runtime_dir: &Path, pid: u32, started: Option<&str>) -> Option<String> {
    let now = attach::own_info(runtime_dir, pid)?;
    let newer = now.started.is_some() && now.started.as_deref() != started;
    (newer && !now.loopback).then_some(now.url)
}

fn restart(runtime_dir: &Path, server: &ListedServer, end_kernels: bool) -> Result<()> {
    let api = Api::new(server, ASK_LIMIT);
    let (status, before) = api
        .get("api/status")
        .with_context(|| format!("asking the server at {}", server.url))?;
    if status != 200 {
        bail!("{}", refusal(status, &before, &HashMap::new()));
    }
    let names = names(&api);
    let started = attach::own_info(runtime_dir, server.pid).and_then(|i| i.started);
    let (status, answer) = api
        .post("api/server/restart", &json!({"end_kernels": end_kernels}))
        .with_context(|| format!("asking the server at {}", server.url))?;
    if status != 202 {
        bail!("not restarted: {}", refusal(status, &answer, &names));
    }
    let (kept, ended) = (ids(&answer["kept"]), ids(&answer["ended"]));
    eprintln!("ganymede: restarting the server at {}", server.url);

    let deadline = Instant::now() + BACK_LIMIT;
    loop {
        // A server that now listens beyond loopback can't be asked, and is
        // never sent the token: its info file tells it from the one before.
        if let Some(url) = moved(runtime_dir, server.pid, started.as_deref()) {
            println!(
                "Restarted: the server now listens at {url}, which is not on loopback, so it \
                 was not asked how many of the {} it kept.",
                count(kept.len())
            );
            return Ok(());
        }
        // Read again each time: a changed config moves the server.
        if let Some(now) = attach::running_servers(runtime_dir)
            .into_iter()
            .find(|s| s.pid == server.pid)
        {
            let api = Api::new(&now, Duration::from_secs(5));
            if let Ok((200, after)) = api.get("api/status") {
                if after["started"] != before["started"] {
                    let there = api.list("api/kernels");
                    let back = kept
                        .iter()
                        .filter(|id| there.iter().any(|k| k["id"].as_str() == Some(id)))
                        .count();
                    let version = after["ganymede_version"].as_str().unwrap_or("?");
                    let ended = match ended.len() {
                        0 => String::new(),
                        n => format!(", ended {}", count(n)),
                    };
                    println!(
                        "Restarted: Ganymede {version}, kept {}{ended}.",
                        count(back)
                    );
                    if back != kept.len() {
                        bail!(
                            "{} could not be kept; see the server's log",
                            count(kept.len() - back)
                        );
                    }
                    return Ok(());
                }
            }
        }
        if !attach::pid_is_alive(server.pid) {
            bail!("the server exited instead of restarting; see its log");
        }
        if Instant::now() >= deadline {
            bail!(
                "the server was not back within {} s; see its log",
                BACK_LIMIT.as_secs()
            );
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn server(pid: u32, restart_in_place: bool) -> ListedServer {
        ListedServer {
            pid,
            url: format!("http://127.0.0.1:{pid}/"),
            serves: "/root".into(),
            token: None,
            restart_in_place,
        }
    }

    #[test]
    fn the_server_is_the_only_one_that_can_or_the_one_named() {
        let why = |servers, pid| match choose(servers, pid) {
            Ok(s) => panic!("chose {}", s.pid),
            Err(e) => e.to_string(),
        };
        let one = vec![server(1, false), server(2, true)];
        assert_eq!(choose(one.clone(), None).unwrap().pid, 2);
        assert_eq!(choose(one.clone(), Some(2)).unwrap().pid, 2);
        assert!(why(one.clone(), Some(1)).contains("can't restart in place"));
        assert!(why(one, Some(3)).contains("no running Ganymede server with pid 3"));
        assert!(why(vec![], None).contains("no running Ganymede server"));
        assert!(why(vec![server(1, false)], None).contains("can't restart in place"));
        let two = why(vec![server(1, true), server(2, true)], None);
        assert!(two.contains("--pid") && two.contains("pid 1") && two.contains("pid 2"));
    }

    #[test]
    fn a_refusal_names_the_kernels() {
        let names = HashMap::from([("a".to_string(), "python3, nb.ipynb".to_string())]);
        let said = refusal(
            409,
            &json!({"message": "busy", "reason": "busy", "kernels": ["a", "b"]}),
            &names,
        );
        assert_eq!(said, "busy\n  python3, nb.ipynb (a)\n  b");
        let said = refusal(
            409,
            &json!({"message": "some", "reason": "would_end", "kernels": []}),
            &names,
        );
        assert!(said.contains("--end-kernels"));
        assert_eq!(
            refusal(500, &Value::Null, &names),
            "the server answered 500"
        );
    }
}
