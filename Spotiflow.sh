#!/bin/bash
set -euo pipefail
umask 077
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
mode=${1:-install}
case "$mode" in quick|timing|compare|librespot|install|rebuild|auto|manual|check|rollback) ;; *) exit 2;; esac
self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
state="$HOME/Developer/Spotiflow"
logs="$HOME/Library/Logs/Spotiflow"
dest="$HOME/Applications/Spotiflow.app"
mkdir -p "$state" "$logs" "$HOME/Applications"
if [[ "$mode" == quick || "$mode" == timing || "$mode" == compare ]]; then
  exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$dest/Contents/Info.plist")
  if [[ "$mode" == compare ]]; then export SPOTIFLOW_USE_HELPER=1; else unset SPOTIFLOW_USE_HELPER; fi
  unset SPOTIFLOW_LIBRESPOT SPOTIFLOW_SINGLE_TEST
  if [[ "$mode" == quick ]]; then echo "Using playlist-preserving timing mode."; mode=timing; fi
  if codesign --verify --deep --strict "$dest" 2>/dev/null; then
    echo "Installed app signature verified."
  else
    echo "Installed app signature check failed. Stopping."
    exit 1
  fi
  for part in "$dest" "$dest/Contents/MacOS/session-helper"; do
    if codesign -d --verbose=4 "$part" 2>&1 | grep -Fx 'Authority=Spotifast Local Signing' >/dev/null; then
      echo "${part##*/} uses Spotifast Local Signing"
    else
      echo "${part##*/} uses another signing identity or ad hoc signing"
    fi
  done
  echo "Timing $mode. Use Soloist and click a few playlist tracks. Quit with Command-Q."
  SPOTIFLOW_TIMING=1 "$dest/Contents/MacOS/$exe" 2>&1 |
    awk '/^Spotiflow ([0-9]+ ms: |direct play: |art: |rows: |play: |selection to matching playing state: )/ {
      if ($2 ~ /^[0-9]+$/) {
        if (!start) start=$2
        printf "+%.0f ms  %s\n", $2-start, substr($0,index($0,"ms: ")+4)
        if ($4=="selected") { pick=$2; pending=1; buffering=0 }
        if (pending && $4=="Soloist" && $5=="buffering" && !buffering) buffering=$2
        if (pending && buffering && $4=="Soloist" && $5=="playing") {
          printf "Selection to playing event %.0f ms (before buffering %.0f ms, buffering %.0f ms)\n", $2-pick, buffering-pick, $2-buffering
          pending=0
        }
      } else print
      fflush()
    }' |
    tee "$logs/play-$mode.log"
  exit 0
fi
if [[ "$mode" == librespot ]]; then
  test -f "$dest/Contents/Resources/flow-native" || { echo "Rebuild first."; exit 1; }
  exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$dest/Contents/Info.plist")
  echo "Starting Spotiflow with built-in playback. Only timing labels are printed."
  SPOTIFLOW_LIBRESPOT=1 SPOTIFLOW_TIMING=1 "$dest/Contents/MacOS/$exe" 2>&1 |
    awk '/^Spotiflow [0-9]+ ms: / {print; fflush()}' | tee "$logs/native-timing.log"
  exit 0
fi
if ! mkdir "$state/lock" 2>/dev/null; then echo "Another build or stale lock at $state/lock"; exit 1; fi
log="$logs/$(date +%Y%m%d-%H%M%S).log"
notify(){ echo "$1"; /usr/bin/osascript -e "display notification \"$1\" with title \"Spotiflow\"" || true; }
finish(){
  rc=$?
  rmdir "$state/lock" || true
  if [[ $rc != 0 ]]; then
    notify "Update failed. Check Library/Logs/Spotiflow."
    open -R "$log" || true
  fi
}
trap finish EXIT
if [[ "$mode" == install || "$mode" == rebuild || "$mode" == rollback ]]; then exec > >(tee "$log") 2>&1; else exec >>"$log" 2>&1; fi
echo "Spotiflow $mode $(date)"
swap(){
python3 - "$1" "$2" <<'PY'
import ctypes,os,sys
fn=ctypes.CDLL(None,use_errno=True).renamex_np
if fn(os.fsencode(sys.argv[1]),os.fsencode(sys.argv[2]),2):
    raise OSError(ctypes.get_errno(),"macOS bundle exchange failed")
PY
}
if [[ "$mode" == rollback ]]; then
  last=$(cat "$state/previous")
  codesign --verify --deep --strict "$last"
  swap "$last" "$dest"
  echo "Rolled back. Relaunch Spotiflow."
  exit 0
fi
unset CODESIGN_IDENTITY LOCAL_CODESIGN_IDENTITY GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
version=0.19.0
if [[ "$mode" == install && -e "$dest" ]]; then
  echo "Spotiflow is already installed. Use manual to check for updates."
  exit 0
fi
if [[ "$mode" == rebuild ]]; then
  version=$(cat "$dest/Contents/Resources/flow-version")
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
elif [[ "$mode" != install ]]; then
  current=$(cat "$dest/Contents/Resources/flow-version")
  version=$(curl --max-time 25 -fsSL https://api.github.com/repos/crmne/spotifast/releases/latest | python3 -c 'import json,sys,re
r=json.load(sys.stdin)
tag=r["tag_name"]
assert re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+",tag) and not r["prerelease"] and not r["draft"]
print(tag[1:])')
  echo "Installed $current, upstream $version"
  if python3 -c 'import sys;sys.exit(tuple(map(int,sys.argv[1].split(".")))>tuple(map(int,sys.argv[2].split("."))))' "$version" "$current"; then
    if [[ "$mode" == manual ]]; then notify "Already up to date."; fi
    exit 0
  fi
  if [[ "$mode" == check ]]; then notify "Release available. Choose Check for updates to build."; exit 0; fi
  if [[ "$mode" == auto && -f "$state/failed-$version" ]]; then exit 0; fi
  touch "$state/failed-$version"
fi
work=$(mktemp -d "$state/build.XXXXXXXX")
cp "$self" "$work/Spotiflow.sh"
if [[ ! -d "$state/baseline-v2" ]]; then
  src="$HOME/spotifast"
  git clone --no-local --quiet "$src" "$work/baseline"
  grep -qx 'version = "0.19.0"' "$work/baseline/Cargo.toml"
  git -C "$src" diff --binary HEAD -- Cargo.toml Cargo.lock src packaging/macos > "$work/local.patch"
  if [[ -s "$work/local.patch" ]]; then git -C "$work/baseline" apply "$work/local.patch"; fi
  if [[ -f "$src/src/api/catalog_cache.rs" ]]; then cp "$src/src/api/catalog_cache.rs" "$work/baseline/src/api/"; fi
  git -C "$work/baseline" add -f Cargo.toml Cargo.lock src packaging/macos
  git -C "$work/baseline" diff --cached --binary HEAD > "$work/baseline/local.patch"
  mv "$work/baseline" "$state/baseline-v2"
fi
git clone -q --local "$state/baseline-v2" "$work/source"
cd "$work/source"
if [[ "$version" != 0.19.0 ]]; then
  git fetch --no-tags https://github.com/crmne/spotifast.git "refs/tags/v$version"
  base_commit=$(git rev-parse HEAD)
  git checkout --detach FETCH_HEAD
  if git diff --unified=0 "$base_commit" HEAD -- src | grep '^+[^+]' | grep -i 'api[.]spotify[.]com' > "$work/new-api-lines"; then
    echo "New Web API references require review."
    exit 1
  fi
fi
grep -Fxq "version = \"$version\"" Cargo.toml
if [[ -s "$state/baseline-v2/local.patch" ]]; then git apply --3way "$state/baseline-v2/local.patch"; fi
echo "Spotiflow dependency check v3"
if grep -q 'httpdate::' src/api/client.rs; then
  if ! grep -Eq '^httpdate[[:space:]]*=' Cargo.toml; then
    git apply - <<'FLOW_MANIFEST'
diff --git a/Cargo.toml b/Cargo.toml
index 693e523..90038f4 100644
--- a/Cargo.toml
+++ b/Cargo.toml
@@ -192,6 +192,7 @@ reqwest = { version = "0.13", default-features = false, features = ["rustls-no-p
 # HTTP proxy (environment, and the OS proxy on macOS and Windows).
 hyper-util = { version = "0.1", default-features = false, features = ["client-proxy", "client-proxy-system"] }
 http = "1"
+httpdate = "1"
 # `fs` is used by the playlist cache in `backend.rs`. On Linux the MPRIS
 # dependency happens to turn it on, which is why leaving it out built
 # there and nowhere else. `net` is the local HTTP-proxy tests. `signal`
FLOW_MANIFEST
  fi
  if ! python3 -c 'import sys; sys.exit(0 if "\n \"httpdate\"," in open("Cargo.lock").read().split("name = \"spotifast\"\n",1)[1].split("[[package]]",1)[0] else 1)'; then
    git apply - <<'FLOW_LOCK'
diff --git a/Cargo.lock b/Cargo.lock
index 450ecda..e8a7278 100644
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -6408,6 +6408,7 @@ dependencies = [
  "harfrust 0.12.0",
  "hmac 0.12.1",
  "http",
+ "httpdate",
  "hyper-util",
  "image",
  "jiff 1.1.1",
FLOW_LOCK
  fi
  echo "Verified httpdate in Spotifast dependency files"
fi
sat="$work/spotatui"
git clone --depth 1 --branch v0.50.0 https://github.com/LargeModGames/spotatui.git "$sat"
[[ "$(git -C "$sat" rev-parse HEAD)" == bad01e74b2de8d425ec821d1b84c05b12a3afa34 ]]
cat > "$work/transport.rs" <<'END_FILE'

mod zero_transport {
    use super::{ApiError,Value,Result};
    use tokio::io::{AsyncBufReadExt,AsyncWriteExt,BufReader};
    use tokio::process::{Child,ChildStdin,ChildStdout,Command};
    use std::process::Stdio;
    struct Pipe {
        _process: Child,
        input: ChildStdin,
        output: BufReader<ChildStdout>,
    }
    use tokio::sync::{mpsc, oneshot, Mutex, MutexGuard};
    struct Job {
        lane: usize,
        cancelling: bool,
        line: Vec<u8>,
        answer: oneshot::Sender<String>,
        // Keep a cancelled request's slot until its response has drained.
        _guard: MutexGuard<'static, ()>,
        deadline: tokio::time::Instant,
    }
    static PIPE: Mutex<Option<mpsc::Sender<Job>>> = Mutex::const_new(None);
    static LANES: [Mutex<()>; 7] = [const { Mutex::const_new(()) }; 7];
    fn search_lane(query:&[(&str,String)]) -> usize {
        match query.iter().find(|(k,_)| *k=="type").map(|(_,v)| v.as_str()) {
            Some("artist") => 3, Some("track") => 4, _ => 5,
        }
    }
    fn route_lane(verb:&str, path: &str) -> usize {
        if verb=="GET" && path=="/me/player/devices" { return 6; }
        if verb=="GET" && matches!(path,"/me"|"/me/player"|"/me/player/queue") {return 2;}
        match path {
            "/me" | "/me/player" | "/me/player/devices" | "/me/player/play" |
            "/me/player/pause" | "/me/player/next" | "/me/player/previous" |
            "/me/player/seek" | "/me/player/shuffle" | "/me/player/repeat" |
            "/me/player/volume" | "/me/player/queue" => 0,
            _ => 1,
        }
    }

    // One outstanding command per lane. No retries for uncertain writes.
    async fn serve(mut pipe: Pipe, mut rx: mpsc::Receiver<Job>) -> std::io::Result<()> {
        let mut replies = pipe.output.lines();
        let mut pending: [Option<Job>;7] = std::array::from_fn(|_|None);
        loop {
            let next = pending.iter().flatten().map(|j| j.deadline).min();
            tokio::select! {
                _ = async { if let Some(at) = next { tokio::time::sleep_until(at).await; } }, if next.is_some() => break,
                lane = std::future::poll_fn(|cx| {
                    for (index,slot) in pending.iter_mut().enumerate().skip(3).take(3) {
                        if let Some(job) = slot && !job.cancelling && job.answer.poll_closed(cx).is_ready() {
                            return std::task::Poll::Ready(index);
                        }
                    }
                    std::task::Poll::Pending
                }) => {
                    // Do not reuse the slot until the original reply or a
                    // cancellation acknowledgement has been read.
                    if let Some(job) = &mut pending[lane] {
                        job.cancelling = true;
                        tokio::time::timeout_at(job.deadline, async {
                            pipe.input.write_all(&[b'0'+lane as u8,b'\n']).await?;
                            pipe.input.flush().await
                        }).await.map_err(|_|std::io::ErrorKind::TimedOut)??;
                    }
                }
                job = rx.recv() => {
                    let Some(job) = job else {break};
                    if job.answer.is_closed() {continue}
                    let lane = job.lane;
                    if pending[lane].is_some() {break}
                    tokio::time::timeout_at(job.deadline, async {
                        pipe.input.write_all(&job.line).await?;
                        pipe.input.flush().await
                    }).await.map_err(|_|std::io::ErrorKind::TimedOut)??;
                    pending[lane]=Some(job);
                }
                reply = replies.next_line() => {
                    let Some(mut line) = reply? else {break};
                    let lane = match line.as_bytes().first() {
                        Some(b'0') => 0, Some(b'1') => 1, Some(b'2') => 2, Some(b'3') => 3, Some(b'4') => 4, Some(b'5') => 5, Some(b'6') => 6, _ => break,
                    };
                    let Some(job) = pending[lane].take() else {break};
                    line.remove(0);
                    let _ = job.answer.send(line);
                }
            }
        }
        Ok(())
    }
    fn failed(_: impl std::fmt::Display) -> ApiError {
        ApiError::Network("Local Spotatui helper failed. No Web API fallback.".into())
    }
    fn start() -> Result<Pipe> {
        let path = std::env::current_exe().map_err(failed)?.with_file_name("session-helper");
        #[cfg(test)]
        let path = std::env::var_os("ZERO_TEST_HELPER").map(std::path::PathBuf::from).unwrap_or(path);
        let mut child = Command::new(path).stdin(Stdio::piped()).stdout(Stdio::piped())
            .kill_on_drop(true).spawn().map_err(failed)?;
        Ok(Pipe {
            input: child.stdin.take().ok_or_else(||failed("stdin"))?,
            output: BufReader::new(child.stdout.take().ok_or_else(||failed("stdout"))?),
            _process: child,
        })
    }
    fn validate(path:&str) -> Result<()> {
        if !path.starts_with('/') || path.starts_with("//") || path.contains("..") ||
            path.contains(':') || path.contains('?') || path.contains('#') {
            return Err(ApiError::Status{status:400,message:"Expected a local session route.".into()});
        }
        Ok(())
    }
    pub(super) async fn call(verb:&str,path:&str,query:&[(&str,String)],body:Option<&Value>) -> Result<String> {
        validate(path)?;
        let lane = if verb=="GET" && path=="/search" { search_lane(query) } else { route_lane(verb,path) };
        let began = std::time::Instant::now();
        let guard = LANES[lane].lock().await;
        let queued = began.elapsed();
        let mut line = vec![b'0'+lane as u8];
        serde_json::to_writer(&mut line,&(verb,path,query,body)).map_err(failed)?;
        line.push(b'\n');
        let (answer, response) = oneshot::channel();
        let deadline = tokio::time::Instant::now()+std::time::Duration::from_secs(50);
        {
            let mut slot = PIPE.lock().await;
            if slot.as_ref().is_none_or(|tx|tx.is_closed()) {
                let pipe = start()?;
                let (tx,rx) = mpsc::channel(7);
                tokio::spawn(async move {let _ = serve(pipe,rx).await;});
                *slot=Some(tx);
            }
            slot.as_ref().unwrap().try_send(Job{lane,cancelling:false,line,answer,_guard:guard,deadline})
                .map_err(|_|failed("dispatch"))?;
        }
        let reply = tokio::time::timeout_at(deadline,response).await.map_err(failed)?.map_err(failed)?;
        if (3..=5).contains(&lane) && std::env::var_os("SPOTIFLOW_TIMING").is_some() {
            eprintln!("Spotiflow search lane {} queued {} ms, response {} ms",lane,queued.as_millis(),began.elapsed().saturating_sub(queued).as_millis());
        }
        if path=="/me/player/play" && std::env::var_os("SPOTIFLOW_TIMING").is_some() {
            eprintln!("Spotiflow play: queued {} ms, request {} ms",queued.as_millis(),began.elapsed().saturating_sub(queued).as_millis());
        }
        // The pinned helper emits a single-key JSON envelope on success.
        // Leave decoding to the typed caller, and release the pipe immediately.
        if let Some(data) = reply.trim_end().strip_prefix(r#"{"data":"#).and_then(|s| s.strip_suffix('}')) {
            return Ok(data.to_owned());
        }
        let result:Value = serde_json::from_str(&reply).map_err(failed)?;
        if let Some(data)=result.get("data") {return Ok(data.to_string())}
        Err(ApiError::Status {
            status:result["code"].as_u64().unwrap_or(502) as u16,
            message:result["error"].as_str().unwrap_or("Unsupported session request").to_string()
        })
    }
    #[test]
    fn zero_session_routes_search_lanes() {
        let a=search_lane(&[("type","artist".to_owned())]);
        let b=search_lane(&[("type","track".to_owned())]);
        let c=search_lane(&[("type","album".to_owned())]);
        assert_eq!((a,b,c),(3,4,5));
        assert_eq!(route_lane("GET","/me/player/devices"),6);
        for path in ["/me","/me/player","/me/player/queue"] {
            assert_eq!(route_lane("GET",path),2);
        }
        assert!(route_lane("GET","/artists/id/albums")<3);
    }
    #[test]
    fn zero_session_routes() {
        assert!(validate("/artists/abc/albums").is_ok());
        for path in ["https://api.spotify.com/v1/me", "//example.com", "/../me"] {
            assert!(validate(path).is_err());
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn zero_session_routes_cancel_in_flight_search() {
        // Exercise the real transport with a deterministic child. It will
        // not release the first request until it gets the cancel frame.
        static TEST:Mutex<()> = Mutex::const_new(());
        tokio::time::timeout(std::time::Duration::from_secs(8),async {
            let mut child=Command::new("/bin/sh").arg("-c").arg(r#"
                read -r a && test "$a" = "3old" || exit 1
                read -r b && test "$b" = "4song" || exit 2
                echo 4ready
                read -r cancel && test "$cancel" = 3 || exit 3
                echo 3cancelled
                read -r c && test "$c" = "3new" || exit 4
                echo 3fresh
            "#).stdin(Stdio::piped()).stdout(Stdio::piped()).kill_on_drop(true).spawn().unwrap();
            let pipe=Pipe { input:child.stdin.take().unwrap(), output:BufReader::new(child.stdout.take().unwrap()), _process:child };
            let (tx,rx)=mpsc::channel(7);
            let actor=tokio::spawn(serve(pipe,rx));
            async fn send_test(tx:&mpsc::Sender<Job>,lane:usize,line:&str)->oneshot::Receiver<String>{
                static ARTIST:Mutex<()> = Mutex::const_new(());
                let (answer,rx)=oneshot::channel();
                let guard=if lane==3 { ARTIST.lock().await } else { TEST.lock().await };
                assert!(tx.send(Job{lane,cancelling:false,line:format!("{line}\n").into_bytes(),answer,
                    _guard:guard,deadline:tokio::time::Instant::now()+std::time::Duration::from_secs(6)}).await.is_ok());
                rx
            }
            let old=send_test(&tx,3,"3old").await;
            assert_eq!(send_test(&tx,4,"4song").await.await.unwrap(),"ready");
            drop(old);
            assert_eq!(send_test(&tx,3,"3new").await.await.unwrap(),"fresh");
            drop(tx);
            actor.await.unwrap().unwrap();
        }).await.expect("search lane blocked");
    }

    #[tokio::test]
    async fn zero_session_routes_typed() {
        if std::env::var_os("ZERO_TEST_HELPER").is_none() {return}
        assert_ne!(route_lane("GET","/me/player"),route_lane("PUT","/me/player/play"));
        assert_ne!(route_lane("GET","/me/player/queue"),route_lane("POST","/me/player/queue"));
        assert_ne!(route_lane("PUT","/me/player/play"),route_lane("GET","/artists/x/albums"));
        assert_eq!(route_lane("PUT","/me/player/play"),route_lane("PUT","/me/player/pause"));
        let browse = LANES[1].lock().await;
        let me = tokio::time::timeout(std::time::Duration::from_secs(52),call("GET","/me",&[],None)).await.unwrap().unwrap();
        drop(browse);
        let user:super::User = serde_json::from_str(&me).expect("profile schema");
        let id_only=call("GET","/me",&[("flow_identity","1".to_owned())],None).await.unwrap();
        let verified:super::User=serde_json::from_str(&id_only).expect("identity schema");
        assert_eq!(verified.id,user.id);
        let held=LANES[2].lock().await;
        let independent=tokio::time::timeout(std::time::Duration::from_secs(2),LANES[route_lane("GET","/me/player/devices")].lock()).await.expect("device discovery blocked by metadata");
        drop(independent);
        drop(held);
        assert!(!user.id.is_empty());
        let q=[("limit","2".to_owned()),("include_groups","album".to_owned())];
        let (albums,profile) = tokio::join!(
            call("GET","/artists/3fMbdgg4jU18AjLCKBhRSm/albums",&q,None),
            call("GET","/me",&[],None)
        );
        let again:super::User=serde_json::from_str(&profile.unwrap()).unwrap();
        assert_eq!(again.id,user.id);
        let page=albums.unwrap();
        let parsed:super::Page<super::Album>=serde_json::from_str(&page).expect("album schema");
        assert!(!parsed.items.is_empty() && parsed.items.iter().all(|a| !a.id.is_empty() && a.album_group.as_deref()==Some("album")));
        let err=call("GET","/unsupported-test",&[],None).await.unwrap_err();
        assert_eq!(err.status(),Some(501));
        drop(PIPE.lock().await.take());
    }
}

END_FILE
cat > "$work/helper.rs" <<'END_FILE'

// A private stdin/stdout protocol. No network listener or developer token.
pub async fn zero_serve() -> anyhow::Result<()> {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
    let output = tokio::sync::Mutex::new(tokio::io::stdout());
    let (play, commands) = tokio::sync::mpsc::channel::<String>(1);
    let (device, devices_rx) = tokio::sync::mpsc::channel::<String>(1);
    let (poll, states) = tokio::sync::mpsc::channel::<String>(1);
    let (browse, reads) = tokio::sync::mpsc::channel::<String>(1);
    let (artist, artists) = tokio::sync::mpsc::channel::<String>(2);
    let (track, tracks) = tokio::sync::mpsc::channel::<String>(2);
    let (other, extras) = tokio::sync::mpsc::channel::<String>(2);
    let dispatch = async move {
        let mut input = tokio::io::BufReader::new(tokio::io::stdin()).lines();
        while let Some(line) = input.next_line().await? {
            let tx = match line.as_bytes().first() {
                Some(b'0') => &play, Some(b'1') => &browse, Some(b'2') => &poll,
                Some(b'3') => &artist, Some(b'4') => &track, Some(b'5') => &other, Some(b'6') => &device,
                _ => anyhow::bail!("Invalid session lane"),
            };
            tx.send(line).await.map_err(|_|anyhow::anyhow!("Channel closed"))?;
        }
        Ok::<(),anyhow::Error>(())
    };
    async fn worker(mut jobs: tokio::sync::mpsc::Receiver<String>,
                    output: &tokio::sync::Mutex<tokio::io::Stdout>) -> anyhow::Result<()> {
    // Scoped to this helper and session, bounded to 16 responses per search worker.
    let mut cache = std::collections::VecDeque::<(std::sync::Weak<SpotifySession>, String, std::time::Instant, Value)>::new();
    while let Some(line) = jobs.recv().await {
        // A cancel arriving after a completed reply needs no second reply.
        if line.len()==1 { continue; }
        let searching = matches!(line.as_bytes()[0], b'3'..=b'5');
        type Request = (String, String, Vec<(String,String)>, Option<Value>);
        let (verb, path, pairs, body): Request = serde_json::from_str(&line[1..])?;
        let method = Method::from_bytes(verb.as_bytes())?;
        let query = pairs.iter().map(|(k,v)| (k.as_str(),v.clone())).collect::<Vec<_>>();
        let answer = async {
            let Some(route) = Route::parse(&method, &path) else {
                return json!({"error":"Spotatui does not support this operation.","code":501});
            };
            let live = match session::current().await {
                Ok(s) => s,
                Err(e) => return json!({"error":e.message(),"code":409}),
            };
            if live.username() != include_str!("zero-account.txt").trim() {
                return json!({"error":"Spotatui and the selected Spotifast account differ.","code":409});
            }
            if method == Method::GET && path == "/me" {
                // Identity has already been checked against the live session.
                // The observer starts while Soloist boots, and the display
                // profile follows independently of verification.
                // The observer's OnceCell also handles a simultaneous first play.
                let session = live.clone();
                tokio::spawn(async move { let _ = session.observer().await; });
                if query_value(&query, "flow_identity") == Some("1") {
                    return json!({"data":user_json(&live.username(), &live.country(), &Value::Null)});
                }
            }
            if searching {
                cache.retain(|(session,_,at,_)| at.elapsed().as_secs()<90
                    && session.ptr_eq(&std::sync::Arc::downgrade(&live)));
                if let Some((_,_,_,data)) = cache.iter().find(|(_,key,_,_)| key==&line) {
                    return json!({"data":data});
                }
            }
            let work = Box::pin(run(&live, route, &query, body.as_ref()));
            let result = if searching {
                tokio::select! {
                    biased;
                    _ = jobs.recv() => return json!({"error":"Search superseded","code":499}),
                    result = work => result,
                }
            } else { work.await };
            match result {
                Ok(data) => {
                    if searching {
                        if cache.len()>=16 { cache.pop_front(); }
                        cache.push_back((std::sync::Arc::downgrade(&live),line.clone(),std::time::Instant::now(),data.clone()));
                    }
                    Value::Object(serde_json::Map::from_iter([("data".to_owned(),data)]))
                },
                Err(e) => {
                    let code = e.downcast_ref::<SpotifyApiError>().map(|x|x.status.as_u16()).unwrap_or(502);
                    json!({"error":"Spotatui session request failed.","code":code})
                }
            }
        };
        let response = tokio::time::timeout(std::time::Duration::from_secs(45),answer)
            .await.unwrap_or_else(|_| json!({"error":"Spotify session timed out.","code":504}));
        let mut bytes = vec![line.as_bytes()[0]];
        serde_json::to_writer(&mut bytes,&response)?;
        let mut output = output.lock().await;
        bytes.push(b'\n');
        output.write_all(&bytes).await?;
        output.flush().await?;
    }
    Ok(())
    }
    tokio::try_join!(dispatch,worker(commands,&output),worker(reads,&output),worker(states,&output),worker(devices_rx,&output),worker(artists,&output),worker(tracks,&output),worker(extras,&output))?;
    Ok(())
}

END_FILE
cat > "$work/change.py" <<'END_FILE'
from pathlib import Path as P
import sys,re
sat,work=map(P,sys.argv[1:])
def replace(s,old,new):
    if s.count(old)!=1: raise SystemExit("Unexpected source version at "+old[:55])
    return s.replace(old,new)
p=P("src/api/client.rs")
s=p.read_text()
start=s.index("    async fn send_body(")
a=s.index(" {\n",s.index(") -> Result<",start))+3
b=s.index("\n    }\n",a)
assert 'let url = if path.starts_with("http")' in s[a:b] and '.request(method.clone(), &url)' in s[a:b]
cached="Result<(String, u64)>" in s[start:a]
assert cached or "Result<String>" in s[start:a]
branch='''
        self.provider()?;
        if jpeg.is_some() {
            return Err(ApiError::Status{status:501,message:"Cover upload unavailable in session mode.".into()});
        }
        let _activity = ActivityGuard::begin(&self.activity);
        let text = zero_transport::call(method.as_str(),path,query,body).await?;
        Ok(RETURN_VALUE)
'''.replace("RETURN_VALUE","(text, 0)" if cached else "text")
# Original test-only HTTP transport remains available to the mock-server tests.
s=s[:start]+"    #[cfg(not(test))]\n"+s[start:a]+branch+"    }\n\n    #[cfg(test)]\n"+s[start:]
s+="\n"+(work/"transport.rs").read_text()
p.write_text(s)
d=sat/"src/infra/spotify"
p=d/"session.rs"
s=replace(p.read_text(),'drop_refused_login(install(&mut slot, connect(None).await))','install(&mut slot, connect(None).await)')
p.write_text(replace(s,'session.connect(credentials, true)','session.connect(credentials, false)'))
p=d/"catalog.rs"
s=replace(p.read_text(),'pub async fn artist_albums(','''pub async fn artist_albums(
  wanted: Option<&str>,''')
idx=s.index('pub async fn artist_albums(')
s=s[:idx]+replace(s[idx:],'.flat_map(|(group, albums)| {','''.filter(|(group,_)| wanted.is_none_or(|v| v.is_empty() || v.split(',').any(|g| g == *group)))
    .flat_map(|(group, albums)| {''')
p.write_text(s)
p=d/"router.rs"
s=replace(p.read_text(),'catalog::artist_albums(session, &id, paging(20))','catalog::artist_albums(value("include_groups"), session, &id, paging(20))')
p.write_text(s+'\n'+(work/"helper.rs").read_text())
with (d/'mod.rs').open('a') as f: f.write('\npub use router::zero_serve;\n')
with (sat/'src/lib.rs').open('a') as f: f.write('\npub use infra::spotify::zero_serve;\n')
with (sat/'Cargo.toml').open('a') as f: f.write('\n[[bin]]\nname = "session-helper"\npath = "src/zero_main.rs"\n')
(sat/'src/zero_main.rs').write_text('''#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    spotatui::zero_serve().await
}
''')

p=P('src/app.rs')
s=p.read_text()
s=replace(s, '        } else if !self.soloist_waiting()\n            || self.soloist_settled', '''        } else if !self.soloist_waiting()
            || (self.is_connected() && self.user.is_some()
                && self.soloist_onboarding == crate::settings::SoloistOnboarding::Complete)
            || self.soloist_settled''')
anchor='    fn listening_on_soloist(name: &str) -> (egui::Context, App) {'
s=replace(s,anchor,'''    #[test]
    fn zero_session_routes_feedback_delay() {
        let (ctx, mut app) = listening_on_soloist("flow-wait");
        let key = "spotify:track:test";
        app.set_play_pending(vec![key.to_owned()]);
        assert!(app.play_pending(key));
        assert!(!app.flow_show_wait(&ctx));
        app.pending_play_at = Some(Instant::now() - Duration::from_millis(950));
        assert!(app.flow_show_wait(&ctx));
        app.clear_play_pending();
        assert!(!app.play_pending(key));
        app.backend.shutdown();
    }

    #[test]
    fn zero_session_routes_browse_during_startup() {
        let (_, mut app) = listening_on_soloist("flow-start");
        app.soloist_device_id = None;
        app.soloist_settled = false;
        app.soloist_status = crate::soloist::Status::Starting;
        assert!(app.soloist_waiting());
        assert_eq!(app.soloist_view(), SoloistView::App);
        assert!(app.soloist_recovering());
        app.backend.shutdown();
    }

'''+anchor)
start=s.index('    fn check_for_updates(&mut self, manual: bool) {')
end=s.index('\n    }',start)
assert 'Command::CheckForUpdates' in s[start:end]
s=s[:start]+'''    fn check_for_updates(&mut self, manual: bool) {
        self.last_update_check = Some(Instant::now());
        let mode = if manual { "manual" } else if self.settings.update_automatically { "auto" } else { "check" };
        let result = std::env::current_exe().and_then(|exe| {
            let script = exe.with_file_name("../Resources/Spotiflow.sh");
            std::process::Command::new("/bin/bash").arg(script).arg(mode)
                .stdin(std::process::Stdio::null()).spawn()
        });
        match result {
            Ok(mut child) => {
                std::thread::spawn(move || { let _ = child.wait(); });
                if manual { self.toast("Checking Spotiflow updates. See ~/Library/Logs/Spotiflow".to_string()); }
            }
            Err(_) => self.toast("Could not launch Spotiflow updater".to_string()),
        }'''+s[end:]
p.write_text(s)
p=P("src/theme.rs")
s=p.read_text()
i=s.index("/// An animated busy indicator:")
j=s.index("\n}",s.index("pub fn spinner(",i))
s=s[:i]+'''/// A time-based arc for visible, focused controls.
pub fn spinner(ui: &mut egui::Ui, size: f32, color: Color32) -> Response {
    let (rect, response) = ui.allocate_exact_size(Vec2::splat(size), Sense::hover());
    if ui.is_rect_visible(rect) {
        let (focused, time) = ui.ctx().input(|i| (i.focused, i.time));
        let moving = focused && !crate::motion::reduced(ui.ctx());
        let phase = if moving {
            repaint_after(ui.ctx(), std::time::Duration::from_micros(16_667));
            (time * 1.15).fract() as f32 * std::f32::consts::TAU
        } else { 0.0 };
        let width = (size * 0.12).clamp(1.5, 3.5);
        let radius = ((size - width) * 0.5).max(0.0);
        let points = (0..=32).map(|n| {
            let a = phase + n as f32 * (4.8 / 32.0);
            rect.center() + Vec2::new(a.cos(), a.sin()) * radius
        }).collect();
        ui.painter().add(egui::Shape::line(points, Stroke::new(width, color)));
    }
    response'''+s[j:]
i=s.index("    /// Both spinners,")
j=s.index("        let spinners:",i)
s=s[:i]+'''    #[test]
    fn zero_session_routes_spinner_cadence() {
'''+s[j:]
s=replace(s,'(19..=23).contains(&frames)', '(105..=135).contains(&frames)')
i=s.index("            // Once settled, the indicator")
j=s.index("\n        }\n    }",i)
p.write_text(s[:i]+s[j:])
p=P("src/ui/home.rs")
s=p.read_text()
for field,kind in [('made_for_you','Playlist'),('new_releases','Album'),('top_mixes','Playlist'),('recently_played','PlayHistory'),('top_artists','Artist'),('top_tracks','Track'),('recommendations','Track')]:
    sig=f'fn {field}(app: &mut App, ui: &mut egui::Ui) {{'
    i=s.index(sig)
    j=s.index('\n}',i)
    body=s[i+len(sig):j]
    if field in ('made_for_you','new_releases'):
        body=body.replace('&app.home.'+field,'source').replace('playlists.clone()', 'playlists.as_slice()').replace('albums.clone()', 'albums.as_slice()').replace('Vec::new()', '&[][..]').replace('in &albums','in albums').replace(', &playlists)',', playlists)')
    elif field=='top_mixes':
        body=replace(body,'app\n        .home\n        .top_mixes','source').replace('.cloned()','').replace(', &playlists)',', playlists)')
    else:
        body=replace(body,'app.home.'+field+'.clone()', 'source').replace('in &artists','in artists').replace('seen.insert(id.clone())','seen.insert(id.as_str())').replace('&message,','message,')
    s=s[:i]+sig+f'''
    // Draw against borrowed data. Return the original allocation before
    // deferred actions run, including when the shelf is empty or loading.
    let source = std::mem::replace(&mut app.home.{field}, Loadable::NotLoaded);
    draw_{field}(app, ui, &source);
    app.home.{field} = source;
}}

fn draw_{field}(app: &mut App, ui: &mut egui::Ui, source: &Loadable<Vec<crate::api::models::{kind}>>) {{'''+body+s[j:]
s=replace(s,'    tracks: Loadable<Vec<crate::api::models::Track>>,','    tracks: &Loadable<Vec<crate::api::models::Track>>,')
p.write_text(s)

def edit(file,*changes):
    file=P(file)
    s=file.read_text()
    for old,new in changes:
        s=replace(s,old,new)
    file.write_text(s)
stamp='std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis()'
def mark(label):
    return 'if std::env::var_os("SPOTIFLOW_TIMING").is_some() { eprintln!("Spotiflow {} ms: '+label+'", '+stamp+'); }\n'
edit("src/app.rs",('    fn set_play_pending(&mut self, keys: Vec<String>) {','''    pub(crate) fn flow_show_wait(&self, ctx: &egui::Context) -> bool {
        if let Some(at) = self.pending_play_at
            && let Some(left) = std::time::Duration::from_millis(800).checked_sub(at.elapsed())
        {
            ctx.request_repaint_after(left);
            return false;
        }
        true
    }

    fn set_play_pending(&mut self, keys: Vec<String>) {'''),
('self.set_play_pending(keys);',mark("selected")+'        self.set_play_pending(keys);'))
edit("src/ui/widgets.rs",('''    RowLook {
        unavailable: !app.row_playable(row.item),
        is_current,
        pending: played_copy && app.play_pending(row.item.uri()),
        playing: is_current && app.believed_playing(),''','''    let requested = played_copy && !matches!(row.context, RowContext::Queue)
        && app.play_pending(row.item.uri());
    let starting = requested && !app.play_held();
    RowLook {
        unavailable: !app.row_playable(row.item),
        is_current: is_current || starting,
        pending: requested && app.flow_show_wait(ui.ctx()),
        playing: starting || (is_current && app.believed_playing()),'''))
edit("src/ui/collection.rs",('let now_playing_here = context_here && app.believed_playing();','let now_playing_here = (context_here && app.believed_playing()) || (app.play_pending(uri) && !app.play_held());'),('if app.play_pending(uri) {','if app.play_pending(uri) && app.flow_show_wait(ui.ctx()) {'))
p=P("src/ui/player_bar.rs")
s=p.read_text()
i=s.index('if transport_shows_spinner(app, now) {')
j=s.rindex('let playing = now.is_some_and(|now| now.playing);',0,i)
s=s[:j]+replace(s[j:i],'let playing = now.is_some_and(|now| now.playing);','''let playing = if app.any_play_pending() && !app.play_held() {
        app.believed_playing()
    } else { now.is_some_and(|now| now.playing) };''')+s[i:]
p.write_text(replace(s,'if transport_shows_spinner(app, now) {','if transport_shows_spinner(app, now) && app.flow_show_wait(ui.ctx()) {'))
edit('src/soloist/protocol.rs',
('Some(config),\n        false,','Some(config),\n        true,'),
('    serial: Arc<tokio::sync::Mutex<()>>,','''    serial: Arc<tokio::sync::Mutex<()>>,
    reads: Arc<tokio::sync::Mutex<()>>,'''),
('let _guard = self.serial.lock().await;\n        self.rpc_unlocked(port, body','let _guard = self.reads.lock().await;\n        self.rpc_unlocked(port, body'),
('RemoteAction::Play => return None, // Preserve context, ordering and selected occurrence.', '''RemoteAction::Play => {
            let p = play.as_ref()?;
            let uri = p.context_uri.as_deref()?;
            let id = uri.strip_prefix("spotify:album:").or_else(||uri.strip_prefix("spotify:playlist:"))?;
            if id.is_empty() || !id.bytes().all(|b|b.is_ascii_alphanumeric())
                || !p.uris.is_empty() || p.position_ms != 0
                || p.offset_position.is_some() || p.offset_uri.is_some() { return None; }
            json!({"command":"play","uri":uri})
        },'''),
('crate::api::PlayRequest::context("spotify:album:album"),','crate::api::PlayRequest::context("spotify:album:album").starting_at_index(3),'),
('    fn a_song_on_its_own_goes_through_soloist_play_so_autoplay_follows_it() {','''    fn zero_session_routes_local_context() {
        for uri in ["spotify:album:abc", "spotify:playlist:def"] {
            let p = crate::api::PlayRequest::context(uri);
            assert_eq!(commands(&remote_play(p.clone()),true).unwrap(),vec![json!({"command":"play","uri":uri})]);
            assert!(commands(&remote_play(p.starting_at_index(17)), true).is_none());
        }
    }

    #[test]
    fn a_song_on_its_own_goes_through_soloist_play_so_autoplay_follows_it() {'''),
('let commands = commands(request, self.autoplay())?;', 'let commands = commands(request, self.autoplay())?;\n                '+mark('local control')))
edit('src/soloist/mod.rs',('if changed.elapsed() >= Duration::from_millis(400) {','if kind == "track_changed" || changed.elapsed() >= Duration::from_millis(400) {'),
('if message["status"] == "playing" && !played {','if message["status"] == "playing" { '+mark('Soloist playing')+' } else if message["status"] == "buffering" { '+mark('Soloist buffering')+' }\n                            if message["status"] == "playing" && !played {'))
edit(d/'player.rs',('''  let cluster = observer.cluster();
  let to = target(&cluster, query)?;
  let explicit_device = query_value(query, "device_id").is_some();
  let soloist = is_soloist_device(&cluster, &to);''','''  let (to, soloist, playing) = {
    let cluster = observer.cluster.lock().unwrap_or_else(|e| e.into_inner());
    let to = target(&cluster, query)?;
    let soloist = is_soloist_device(&cluster, &to);
    let playing = is_playing_on(&cluster, &to);
    (to, soloist, playing)
  };
  let explicit_device = query_value(query, "device_id").is_some();'''),
('if is_playing_on(&cluster, &to) {','if playing {'))
edit(d/'router.rs',('''let profile = session
    .session()
    .spclient()
    .get_user_profile(&username, Some(0), Some(0))
    .await
    .ok()''','''let profile = tokio::time::timeout(std::time::Duration::from_millis(500), async {
    session.session().spclient().get_user_profile(&username, Some(0), Some(0)).await
  }).await.ok().and_then(|r| r.ok())'''))
edit('src/backend.rs',('self.on_web_signed_in(source, *token);','self.on_web_signed_in(source, *token, false);'),('self.on_web_signed_in(source, token);','self.on_web_signed_in(source, token, true);'),
('fn on_web_signed_in(&mut self, source: ApiSource, token: crate::auth::StoredToken)', 'fn on_web_signed_in(&mut self, source: ApiSource, token: crate::auth::StoredToken, restored: bool)'),
('self.web_tokens[web_slot(source).index()] = Some(tokens.clone());','tokens.restored.store(restored, std::sync::atomic::Ordering::Relaxed);\n        self.web_tokens[web_slot(source).index()] = Some(tokens.clone());'))
edit('src/api/client.rs',('    remember: std::sync::atomic::AtomicBool,','    pub(crate) restored: std::sync::atomic::AtomicBool,\n    remember: std::sync::atomic::AtomicBool,'),
('remember: std::sync::atomic::AtomicBool::new(false),','restored: std::sync::atomic::AtomicBool::new(false),\n            remember: std::sync::atomic::AtomicBool::new(false),'),
('let pending = self\n            .lease\n            .save(crate::credentials::Grant::Web(token.clone()));','''if self.restored.swap(false, std::sync::atomic::Ordering::Relaxed) { return Ok(()); }
        let pending = self
            .lease
            .save(crate::credentials::Grant::Web(token.clone()));'''),
('*guard = updated;','self.restored.store(false, std::sync::atomic::Ordering::Relaxed);\n                        *guard = updated;'))

# Treat a selected row as one transition, even when the old track reports
# playing, then paused, before the new track arrives.
p=P('src/app.rs')
s=p.read_text()
s=replace(s,'    played_row: Option<PlayedRow>,','    flow_row_at: Option<Instant>,\n    played_row: Option<PlayedRow>,')
s=replace(s,'            played_row: None,','            flow_row_at: None,\n            played_row: None,')
s=replace(s,'    fn reset_data(&mut self) {','    fn reset_data(&mut self) {\n        self.flow_row_at = None;')
s=replace(s,'    fn start_play(&mut self, request: PlayRequest, shuffle_first: bool) {','''    fn start_play(&mut self, request: PlayRequest, shuffle_first: bool) {
        self.flow_row_at = None;''')
s=replace(s,'        self.set_play_pending(keys);','''        self.set_play_pending(keys);
        if request.offset_uri.is_some() || request.offset_position.is_some() {
            self.flow_row_at = Some(Instant::now());
        }''')
s=replace(s,'    fn remote_failed(&mut self, action: RemoteAction, error: &crate::api::ApiError) {','''    fn remote_failed(&mut self, action: RemoteAction, error: &crate::api::ApiError) {
        if matches!(action, RemoteAction::Play) { self.flow_row_at = None; }''')
s=replace(s,'    fn cancel_queued_play(&mut self) {','    fn cancel_queued_play(&mut self) {\n        self.flow_row_at = None;')
s=replace(s,'    fn toggle_play(&mut self) {','''    fn toggle_play(&mut self) {
        let switching = self.flow_row_starting();
        self.flow_row_at = None;''')
i=s.index('    fn toggle_play(&mut self) {')
j=s.index('    fn tick_sleep_timer',i)
s=s[:i]+replace(s[i:j],'let playing = self.now_playing().map(|now| now.playing);','let playing = if switching { Some(true) } else { self.now_playing().map(|now| now.playing) };')+s[j:]
s=replace(s,'    pub(crate) fn flow_show_wait(','''    fn flow_row_starting(&self) -> bool {
        self.flow_row_at.is_some_and(|at| at.elapsed() < Duration::from_millis(1800))
            && self.played_row.is_some() && !self.play_held()
            && self.assumed_context.is_some()
    }

    pub(crate) fn flow_starting_here(&self, uri: &str) -> bool {
        self.flow_row_starting() && self.played_row.as_ref().is_some_and(|row| row.context == uri)
    }

    pub(crate) fn flow_current(&self, uri: &str) -> bool {
        if let Some(intent) = &self.intent_track && self.intent_held(intent) {
            return intent.uri == uri;
        }
        if let Some(now) = &self.frame_now { return now.uri == uri; }
        self.now_playing().is_some_and(|now| now.uri == uri)
    }

    pub(crate) fn flow_show_wait(''')
s=replace(s,'        self.now_playing().is_some_and(|now| now.playing)\n    }\n\n    pub fn playing_context_shuffle','''        if let Some(now) = &self.frame_now { return now.playing; }
        self.now_playing().is_some_and(|now| now.playing)
    }

    pub fn playing_context_shuffle''')
s=replace(s,'                        if let Some((wanted, _)) = self.optimistic_playing\n                            && self','''                        // A still-playing previous track cannot confirm the new selection.
                        let confirmed_row = self.remote.as_ref().is_some_and(|remote|
                            remote.state.is_playing && remote.state.item.as_ref().is_some_and(|item|
                                self.played_row.as_ref().is_some_and(|row| row.uri == item.uri())));
                        if confirmed_row { self.flow_row_at = None; }
                        if let Some((wanted, _)) = self.optimistic_playing
                            && (!wanted || !self.flow_row_starting())
                            && self''')
s=replace(s,'let repeated = rows.iter().filter(|row| holds(row)).count() > 1;', 'let repeated = rows.iter().filter(|row| holds(row)).nth(1).is_some();')
s=replace(s,'        self.apply_actions(ctx);\n        let autoscroll =','''        let interacted = !self.actions.is_empty();
        self.apply_actions(ctx);
        if interacted { ctx.request_repaint(); }
        let autoscroll =''')
s=replace(s,'        self.refresh_frame_now();\n        self.sync_media_controls(ctx);','''        // The first snapshot is still valid on a passive frame. Restore
        // it after apply_actions drops it. Recompute after any interaction.
        self.refresh_frame_now();
        self.sync_media_controls(ctx);''')
s=replace(s,'        self.apply_actions(ctx);\n        if interacted', '''        let snapshot = if !interacted { self.frame_now.take() } else { None };
        self.apply_actions(ctx);
        if interacted''')
s=replace(s,'        self.refresh_frame_now();\n        self.sync_media_controls(ctx);','''        if interacted { self.refresh_frame_now(); } else { self.frame_now = snapshot; }
        self.sync_media_controls(ctx);''')
anchor='    fn zero_session_routes_feedback_delay() {'
s=replace(s,anchor,'''    fn zero_session_routes_playlist_switch() {
        let (_,mut app) = listening_on_soloist("flow-switch");
        let uri = "spotify:playlist:p";
        app.assumed_context = Some(AssumedContext { uri:uri.into(), shuffle:None, at:Instant::now() });
        app.played_row = Some(PlayedRow { context:uri.into(), view:false, index:3, uri:"spotify:track:t".into() });
        app.flow_row_at = Some(Instant::now());
        app.clear_play_pending();
        assert!(app.flow_starting_here(uri));
        assert!(!app.flow_starting_here("spotify:playlist:q"));
        app.flow_row_at = Some(Instant::now()-Duration::from_secs(2));
        assert!(!app.flow_starting_here(uri));
        app.flow_row_at = Some(Instant::now());
        app.cancel_queued_play();
        assert!(!app.flow_starting_here(uri));
        app.backend.shutdown();
    }

    #[test]
'''+anchor)
p.write_text(s)
p=P("src/ui/widgets.rs")
s=p.read_text()
i=s.index('    let played_copy = app.row_is_played_copy(')
j=s.index('    let starting = requested',i)
s=s[:i]+'''    // Resolve a playlist occurrence only for a candidate. Do not build an
    // owned NowPlaying and canonical playlist URI for every visible row.
    let uri = row.item.uri();
    let current = app.flow_current(uri);
    let pending = app.play_pending(uri);
    let played_copy = (current || pending) && !matches!(row.context, RowContext::Queue)
        && app.row_is_played_copy(row.context, row.index, uri);
    let is_current = current && played_copy;
    let requested = pending && played_copy;
'''+s[j:]
p.write_text(s)
edit('src/ui/collection.rs',
('let context_here = app.playing_context_uri().as_deref() == Some(uri.as_str());','''let switching = app.flow_starting_here(uri);
            let context_here = switching || app.playing_context_uri().as_deref() == Some(uri.as_str());'''),
('let now_playing_here = (context_here && app.believed_playing()) || (app.play_pending(uri) && !app.play_held());','let now_playing_here = switching || (context_here && app.believed_playing()) || (app.play_pending(uri) && !app.play_held());'),
('if app.play_pending(uri) && app.flow_show_wait(ui.ctx()) {','if !switching && app.play_pending(uri) && app.flow_show_wait(ui.ctx()) {'))
# Explicit picks carry the start position. Preserve shuffle, but put the
# selected song on the wire first just as the URI-list path does.
edit('src/api/client.rs',('if request.starts_with_uris() {','''if request.starts_with_uris()
            || (request.context_uri.as_deref().is_some_and(|uri|
                uri.starts_with("spotify:playlist:") || uri.starts_with("spotify:album:"))
                && (request.offset_uri.is_some() || request.offset_position.is_some())) {'''))
# Cache just the currently playing item's static metadata in this observer.
# Progress, active device, volume and playback state always come from the cluster.
p=d/'player.rs'
s=replace(p.read_text(),'pub struct Observer {','''pub struct Observer {
  flow_item: Mutex<Option<(String, std::time::Instant, Value)>>,''')
for anchor in ('cluster: Mutex::new(register(session).await?),','cluster: Mutex::new(Cluster::new()),'):
    s=replace(s,anchor,'flow_item: Mutex::new(None),\n      '+anchor)
i=s.index('  let cluster = observer(session).await?.cluster();',s.index('pub async fn playback_state('))
j=s.index('\n}',i)
s=s[:i]+'''  let observer = observer(session).await?;
  let (uri, mut out) = {
    let cluster = observer.cluster.lock().unwrap_or_else(|e| e.into_inner());
    let Some(device) = cluster.device.get(&cluster.active_device_id) else {
      return Ok(Value::Null);
    };
    let state = &cluster.player_state;
    let uri = state.track.uri.to_string();
    let kind = if uri.starts_with("spotify:episode:") { "episode" } else { "track" };
    let out = json!({
      "device": device_json(&cluster.active_device_id, device, true),
      "repeat_state": repeat_state(&cluster),
      "shuffle_state": state.options.shuffling_context,
      "context": context_json(&cluster),
      "timestamp": state.timestamp,
      "progress_ms": progress_ms(&cluster, chrono::Utc::now().timestamp_millis()),
      "is_playing": state.is_playing && !state.is_paused,
      "currently_playing_type": kind,
      "actions": { "disallows": {} },
    });
    (uri,out)
  };
  let cached = observer.flow_item.lock().unwrap_or_else(|e|e.into_inner())
    .as_ref().filter(|(key,at,_)| key == &uri && at.elapsed() < Duration::from_secs(60))
    .map(|(_,_,item)|item.clone());
  out["item"] = if let Some(item) = cached { item }
    else if let Some(item) = playable(session,&uri).await? {
      *observer.flow_item.lock().unwrap_or_else(|e|e.into_inner()) =
        Some((uri,std::time::Instant::now(),item.clone()));
      item
    } else { Value::Null };
  Ok(out)'''+s[j:]
s=replace(s,'let to = target(&observer.cluster(), query)?;', '''let to = {
    let cluster = observer.cluster.lock().unwrap_or_else(|e| e.into_inner());
    target(&cluster, query)?
  };''')
p.write_text(s)
# Avoid re-canonicalizing the same context for each card of a shelf.
p=P('src/ui/home.rs')
s=p.read_text()
for loop,entity in [('    for playlist in playlists {','playlist'),('            for artist in artists {','artist'),('    for row in 0..rows {','')]:
    pad=loop[:len(loop)-len(loop.lstrip())]
    s=replace(s,loop,pad+'let flow_context = app.playing_context_uri();\n'+loop)
    key=(entity+'.' if entity else '')+'uri.as_str()'
    s=replace(s,'app.playing_context_uri().as_deref() == Some('+key+')','flow_context.as_deref() == Some('+key+')')
p.write_text(s)
p=P("src/app.rs")
s=replace(p.read_text(),'.is_some_and(|played| self.current_track_uri().as_ref() != Some(&played.uri))','.is_some_and(|played| !self.flow_row_starting() && !self.flow_current(&played.uri))')
s=replace(s,'if confirmed_row { self.flow_row_at = None; }','''if confirmed_row && let Some(at) = self.flow_row_at.take()
                            && std::env::var_os("SPOTIFLOW_TIMING").is_some()
                        {
                            eprintln!("Spotiflow selection to matching playing state: {} ms",at.elapsed().as_millis());
                        }''')
s=replace(s,'        self.recent_contexts.retain(|held| held != uri);','''        if self.recent_contexts.first().is_some_and(|held| held == uri) { return; }
        self.recent_contexts.retain(|held| held != uri);''')
s=replace(s,'        if interacted { ctx.request_repaint(); }','        if interacted && self.flow_row_at.is_some() { ctx.request_repaint(); }')
s=replace(s,'            && self.played_row.is_some() && !self.play_held()\n            && self.assumed_context.is_some()', '''            && !self.play_held()
            && self.played_row.as_ref().is_some_and(|row| self.assumed_context.as_ref()
                .is_some_and(|context| context.uri == row.context))''')
s=replace(s,'        if let Some(intent) = &self.intent_track && self.intent_held(intent) {','''        if self.flow_row_starting() {
            return self.played_row.as_ref().is_some_and(|row| row.uri == uri);
        }
        if let Some(intent) = &self.intent_track && self.intent_held(intent) {''')
s=replace(s,'    fn flow_row_starting(&self) -> bool {','    pub(crate) fn flow_row_starting(&self) -> bool {')
p.write_text(s)
edit('src/ui/widgets.rs', ('playing: starting || (is_current && app.believed_playing()),','playing: starting || (is_current && (app.flow_row_starting() || app.believed_playing())),'))
edit('src/ui/player_bar.rs',('let playing = if app.any_play_pending() && !app.play_held() {','let playing = if app.flow_row_starting() { true } else if app.any_play_pending() && !app.play_held() {'))
edit('src/app.rs',
('    pub(crate) fn apply(&mut self, action: Action, ctx: &egui::Context) {','''    pub(crate) fn apply(&mut self, action: Action, ctx: &egui::Context) {
        if matches!(&action, Action::Next | Action::Previous | Action::Transfer(_) | Action::SignOut) {
            self.flow_row_at = None;
        }'''),
('if interacted && self.flow_row_at.is_some() { ctx.request_repaint(); }','''if interacted && self.flow_row_starting() {
            ctx.request_repaint();
            ctx.request_repaint_after(Duration::from_millis(1800));
        }'''))

# Search page zero is delivered in independent sections. Later pages keep
# the original SearchMore pagination and serial checks.
p=P('src/backend.rs')
s=p.read_text()
i=s.index('        // Splitting moves playlists',s.index('    fn search(&mut self, query: String, serial: u64)'))
j=s.index('\n    }',i)
s=s[:i]+'''        self.emit(Event::Api(Box::new(ApiResponse::SearchStarted {
            query: query.clone(), serial, split: true,
        })));
        // The pinned session search implements these four types and playlists.
        // It has no episode decoder, so do not start an unused desktop query.
        for kind in ["artist", "track", "album", "show"] {
            let task = self.dispatch(ApiRequest::SearchMore {
                query: query.clone(), kind: kind.to_owned(), offset: 0, serial,
            });
            self.search_tasks.push(task);
        }
        let playlists = self.dispatch(ApiRequest::SearchPlaylists { query, serial });
        self.search_tasks.push(playlists);'''+s[j:]
p.write_text(s)
p=P('src/app.rs')
s=replace(p.read_text(),'const SEARCH_DEBOUNCE: Duration = Duration::from_millis(280);','const SEARCH_DEBOUNCE: Duration = Duration::from_millis(100);')
s=replace(s,'    pub search: SearchState,','    flow_sections: u8,\n    pub search: SearchState,')
s=replace(s,'            search: SearchState::default(),','            flow_sections: 0,\n            search: SearchState::default(),')
s=replace(s,'        self.search.catalogue_pending = !query.is_empty();','        self.flow_sections = 0;\n        self.search.catalogue_pending = !query.is_empty();')
s=replace(s,'                    self.search.playlists_pending = split;', '''                    self.search.playlists_pending = split;
                    self.flow_sections = if split { 15 } else { 0 };''')
i=s.index('            ApiResponse::SearchMore {')
i=s.index('                if serial != self.search.serial',i)
s=s[:i]+'''                if offset == 0 && self.flow_sections != 0 {
                    if serial != self.search.serial || query != self.search.committed { return; }
                    let bit = match kind.as_str() {
                        "artist" => 1, "track" => 2, "album" => 4, "show" => 8,
                        _ => return,
                    };
                    if self.flow_sections & bit == 0 { return; }
                    self.flow_sections &= !bit;
                    self.search.catalogue_pending = self.flow_sections != 0;
                    match result {
                        Ok(page) => {
                            if let Some(tracks) = &page.tracks {
                                self.request_contains(tracks.items.iter().map(|t|t.uri.clone()).collect());
                            }
                            if self.search.results_serial != serial || self.search.results.get().is_none() {
                                self.search.results = Loadable::Loaded(Default::default());
                                self.search.results_serial = serial;
                                self.remember_search(&query);
                            }
                            if let Some(current) = self.search.results.get_mut() {
                                match kind.as_str() {
                                    "artist" => current.artists = page.artists,
                                    "track" => current.tracks = page.tracks,
                                    "album" => current.albums = page.albums,
                                    "show" => current.shows = page.shows,
                                    _ => unreachable!(),
                                }
                            }
                        }
                        Err(error) => self.search_failed(&kind, error),
                    }
                    return;
                }
'''+s[i:]
i=s.index('                self.search.catalogue_pending = false;', s.index('            ApiResponse::Search {\n',i))
s=s[:i]+'                self.flow_sections = 0;\n'+s[i:]
anchor='    fn each_half_of_a_search_shows_as_it_arrives() {'
s=replace(s,anchor,'''    fn zero_session_routes_search_sections() {
        let mut app = test_app("flow-sections");
        let old = searching(&mut app, "old");
        let serial = searching(&mut app, "new");
        let answer = |query: &str, serial, kind: &str| {
            let mut page = crate::api::models::SearchResults::default();
            match kind {
                "artist" => page.artists = Some(Default::default()),
                "album" => page.albums = Some(Default::default()),
                "show" => page.shows = Some(Default::default()),
                _ => page = catalogue_answer(),
            }
            ApiResponse::SearchMore { query: query.into(), serial, kind: kind.into(), offset: 0, result: Ok(page) }
        };
        app.handle_api(answer("old", old, "track"));
        assert!(app.search.results.get().is_none());
        app.handle_api(answer("new", serial, "artist"));
        assert!(app.search.results.get().unwrap().artists.is_some());
        assert!(app.search.catalogue_pending);
        app.handle_api(ApiResponse::SearchPlaylists {
            query: "new".into(), serial, result: Ok(search_page("p")),
        });
        for kind in ["track","artist","show","album"] { app.handle_api(answer("new", serial, kind)); }
        let r = app.search.results.get().unwrap();
        assert!(r.artists.is_some() && r.tracks.is_some() && r.playlists.is_some() && r.shows.is_some() && r.albums.is_some());
        assert!(!app.search.catalogue_pending && !app.search.playlists_pending);
        app.backend.shutdown();
    }

    #[test]
'''+anchor)
p.write_text(s)
# Draw against the existing result pages, restoring them before pagination.
p=P('src/ui/search.rs')
s=p.read_text()
i=s.index('    let results = match &app.search.results {')
j=s.index('    if app.search.filter != SearchFilter::All {',i)
render=s[i:j]
render=replace(render,'    let results = match &app.search.results {','    let results = match source {')
render=replace(render,'Loadable::Loaded(results) => results.clone(),','Loadable::Loaded(results) => results,')
render=render.replace('ui, &results','ui, results')
s=s[:i]+'''    let source = std::mem::replace(&mut app.search.results, Loadable::NotLoaded);
    flow_draw_search(app, ui, &source, pending);
    app.search.results = source;
    if app.search.results.get().is_none_or(|r|r.is_empty()) { return; }
'''+s[j:]
i=s.index('fn recent(')
s=s[:i]+'''fn flow_draw_search(app: &mut App, ui: &mut egui::Ui, source: &Loadable<SearchResults>, pending: bool) {
    let palette = app.palette;
'''+render+'}\n\n'+s[i:]
p.write_text(s)

# Native playback uses the existing account-bound engine. An explicit launch
# switches once, before authentication can spawn Soloist. Normal opens respect Settings.
p=P('src/app.rs')
s=p.read_text()
s=replace(s,'        let milkdrop_backdrop = settings.lyrics_milkdrop;', '''        let flow_native = options.restore_sign_in
            && std::env::var("SPOTIFLOW_LIBRESPOT").as_deref() == Ok("1");
        if flow_native { settings.soloist_enabled = false; }
        let milkdrop_backdrop = settings.lyrics_milkdrop;''')
s=replace(s,'            settings_dirty: false,','            settings_dirty: flow_native,')
s=replace(s,'        let soloist_onboarding = session.soloist_onboarding.restore(settings.soloist_enabled);','''        let soloist_onboarding = if flow_native {
            crate::settings::SoloistOnboarding::Complete
        } else { session.soloist_onboarding.restore(settings.soloist_enabled) };''')
s=replace(s,'            session_dirty: false,','            session_dirty: flow_native,')
# Never double-submit a grant when UseBuiltInPlayer delegates to SetSoloist.
s=replace(s,'''                if self.settings.soloist_enabled {
                    self.apply(Action::SetSoloist(false), ctx);
                }
                self.soloist_onboarding = crate::settings::SoloistOnboarding::Complete;
                self.save_session();
                self.apply(Action::EnablePlayback, ctx);''','''                if self.settings.soloist_enabled {
                    self.apply(Action::SetSoloist(false), ctx);
                } else {
                    self.soloist_onboarding = crate::settings::SoloistOnboarding::Complete;
                    self.save_session();
                    self.apply(Action::EnablePlayback, ctx);
                }''')
s=replace(s,'            }\n            Action::RetrySoloist => {','''                if !enabled {
                    self.soloist_onboarding = crate::settings::SoloistOnboarding::Complete;
                    self.save_session();
                    if self.is_connected() { self.apply(Action::EnablePlayback, ctx); }
                }
            }
            Action::RetrySoloist => {''')
# Retired Connect devices can remain in Spotify's next snapshot.
s=replace(s,'    pub soloist_device_id: Option<String>,','''    pub soloist_device_id: Option<String>,
    flow_retired: Option<(String, Instant)>,''')
s=replace(s,'            soloist_device_id: None,','            soloist_device_id: None,\n            flow_retired: None,')
s=replace(s,'''                self.clear_soloist_target();
                self.queued_play = None;''','''                self.flow_retired = if enabled { None } else {
                    self.soloist_device_id.clone().map(|id| (id, Instant::now()))
                };
                self.clear_soloist_target();
                self.queued_play = None;''')
s=replace(s,'    fn remote_elsewhere(&self) -> Option<&RemoteSnapshot> {','''    fn flow_retired_device(&self, id: Option<&str>) -> bool {
        self.flow_retired.as_ref().is_some_and(|(old, at)|
            Some(old.as_str()) == id && at.elapsed() < Duration::from_secs(15))
    }

    fn remote_elsewhere(&self) -> Option<&RemoteSnapshot> {''')
s=replace(s,'            !is_local && (remote.state.is_playing || remote.state.item.is_some())','''            !is_local && !self.flow_retired_device(device.and_then(|d| d.id.as_deref()))
                && (remote.state.is_playing || remote.state.item.is_some())''')
s=replace(s,'            && Some(selected.as_str()) != self.local_device_id.as_deref()','''            && Some(selected.as_str()) != self.local_device_id.as_deref()
            && !self.flow_retired_device(Some(selected.as_str()))''')
s=replace(s,'            Action::Transfer(device_id) => {\n                // The listener','            Action::Transfer(device_id) => {\n                self.flow_retired = None;\n                // The listener')
s=replace(s,'    fn reset_data(&mut self) {','    fn reset_data(&mut self) {\n        self.flow_retired = None;')
# Move the URI vector instead of cloning every String for a local queue.
s=replace(s,'                let mut load = local_load(&request, shuffle);','''                '''+mark('librespot dispatch')+'''                let mut load = flow_owned_load(request, shuffle);''')
s=replace(s,'fn local_load(request: &PlayRequest, shuffle: bool) -> LoadSpec {','''#[cfg(test)]
fn local_load(request: &PlayRequest, shuffle: bool) -> LoadSpec {
    flow_owned_load(request.clone(), shuffle)
}

fn flow_owned_load(mut request: PlayRequest, shuffle: bool) -> LoadSpec {''')
a=s.index('fn flow_owned_load(')
b=s.index('/// What autoplay follows',a)
s=s[:a]+s[a:b].replace('request.uris[0].clone()', 'request.uris.remove(0)').replace('request.context_uri.clone()', 'request.context_uri').replace('request.uris.clone()', 'request.uris').replace('request.offset_uri.clone()', 'request.offset_uri')+s[b:]
s=replace(s,'    fn handle_local(&mut self, state: LocalState) {','''    fn handle_local(&mut self, state: LocalState) {
        if !self.settings.soloist_enabled {
            if state.error.is_some() {
                self.flow_row_at = None;
                if state.error.as_deref() == Some(crate::player::AUDIO_KEY_REFUSED) {
                    '''+mark('librespot audio key refused')+'''
                } else { '''+mark('librespot player error')+''' }
            } else if state.playback == Playback::Playing && !state.loading
                && (self.local.playback != Playback::Playing || self.local.loading
                    || self.local.track_sequence != state.track_sequence) {
                '''+mark('librespot reported playing')+'''
            }
        }''')
s=replace(s,'                let became_ready = !self.local_ready;', '                '+mark('librespot connected')+'                let became_ready = !self.local_ready;')
anchor='    fn listening_on_soloist(name: &str) -> (egui::Context, App) {'
s=replace(s,anchor,'''    #[test]
    fn zero_session_routes_native_switch() {
        let (ctx, mut app) = listening_on_soloist("flow-native");
        app.local_ready = true;
        app.local.connected = true;
        app.local_device_id = Some("mac".into());
        app.apply(Action::SetSoloist(false), &ctx);
        assert!(!app.soloist_waiting());
        app.selected_device = Some("own".into());
        assert_eq!(app.target(), Target::Local);
        app.backend.take_player_commands();
        app.play_request(PlayRequest::tracks(vec!["spotify:track:a".into()]), false);
        assert!(app.backend.take_player_commands().iter().any(|cmd|
            matches!(cmd, PlayerCommand::Load(spec) if spec.context_uri.as_deref() == Some("spotify:track:a"))));
        app.handle_local(local_refusal(1));
        assert!(app.audio_key_banner);
        app.backend.shutdown();
    }

    #[test]
    fn zero_session_routes_native_queue() {
        let mut request = PlayRequest::tracks(vec!["spotify:track:a".into(), "spotify:track:b".into()]);
        request.offset_position = Some(1);
        let ptr = request.uris.as_ptr();
        let load = flow_owned_load(request, true);
        assert_eq!(load.uris.as_ptr(), ptr);
        assert_eq!(load.offset_index, Some(1));
        assert!(load.shuffle.is_none());
    }

'''+anchor)
p.write_text(s)
# An explicit native trial can start without a saved playback grant. Request
# the standard browser grant only on a user play action and never on startup.
edit('src/app.rs',
('    flow_retired: Option<(String, Instant)>,','    flow_retired: Option<(String, Instant)>,\n    flow_native_trial: bool,'),
('            flow_retired: None,','            flow_retired: None,\n            flow_native_trial: flow_native,'),
('        // Covers buttons, row double-clicks, keyboard/media shortcuts and IPC','''        if self.flow_native_trial && !self.settings.soloist_enabled && self.is_connected()
            && !self.local_ready && matches!(self.local_playback, LocalPlayback::Unavailable)
            && matches!(&action, Action::PlayContext { .. } | Action::PlayUris { .. }
                | Action::PlayFromRow { .. } | Action::ShufflePlay(_))
            && matches!(self.target(), Target::Remote(None)) && self.remote_elsewhere().is_none()
        {
            self.flow_native_trial = false;
            self.apply(Action::EnablePlayback, ctx);
        }
        // Covers buttons, row double-clicks, keyboard/media shortcuts and IPC'''),
('    fn handle_playback(&mut self, status: LocalPlayback) {','''    fn handle_playback(&mut self, status: LocalPlayback) {
        if matches!(&status, LocalPlayback::Failed(_)) {
            '''+mark('librespot connection failed')+'''
        }
        if matches!(&status, LocalPlayback::Ready { .. }) { self.flow_native_trial = false; }'''),
('            Target::Remote(device_id) => {\n                self.queued_play = None;\n                self.note_playback_choice(device_id.as_deref());\n                // Soloist cannot load','''            Target::Remote(device_id) => {
                '''+mark('remote device selected')+'''                self.queued_play = None;
                self.note_playback_choice(device_id.as_deref());
                // Soloist cannot load'''))
# Avoid racing a successful automatic reconnect with a new browser request.
edit('src/backend.rs',
('                Command::AuthorizePlayback => self.authorize_playback(),','''                Command::AuthorizePlayback if self.engine.is_some() => {}
                Command::AuthorizePlayback => self.authorize_playback(),'''),
('            let cache = match config.open_cache() {','''            // A disk audio cache can take time to enumerate. Do not block
            // Tokio workers serving the browser and control channel.
            let opened = if config.audio_cache_dir.is_some() {
                let disk = config.clone();
                tokio::task::spawn_blocking(move || disk.open_cache()).await
                    .map_err(|e| e.to_string()).and_then(|r| r.map_err(|e| e.to_string()))
            } else { config.open_cache().map_err(|e| e.to_string()) };
            let cache = match opened {'''))
edit('src/backend.rs',
('    authorize_if_rejected: bool,','    flow_authorize_pending: bool,\n    authorize_if_rejected: bool,'),
('            authorize_if_rejected: false,','            flow_authorize_pending: false,\n            authorize_if_rejected: false,'),
('    fn sign_out(&mut self) {','    fn sign_out(&mut self) {\n        self.flow_authorize_pending = false;'),
('                Command::AuthorizePlayback => self.authorize_playback(),','''                Command::AuthorizePlayback if self.restore_pending[CredentialSlot::Playback.index()] => {
                    self.flow_authorize_pending = true;
                }
                Command::AuthorizePlayback => self.authorize_playback(),'''),
('''        if slot == CredentialSlot::Playback {
            self.start_prerelease();''','''        if slot == CredentialSlot::Playback {
            if std::mem::take(&mut self.flow_authorize_pending) && self.signed_in
                && self.engine.is_none() && !self.engine_busy && !self.waiting_for_network {
                self.authorize_playback();
            }
            self.start_prerelease();'''))
edit('src/app.rs',('        let flow_native = options.restore_sign_in','        '+mark('app initialization')+'        let flow_native = options.restore_sign_in'))

# For an explicit playlist row, the local WebSocket lacks a skip_to field.
# Use our verified existing Connect controller, retaining the playlist context.
p=P("src/soloist/protocol.rs")
s=p.read_text()
s=replace(s,"    reads: Arc<tokio::sync::Mutex<()>>,",'''    reads: Arc<tokio::sync::Mutex<()>>,
    flow_route_failed: Arc<AtomicBool>,
    flow_picks: Arc<tokio::sync::Mutex<()>>,''')
i=s.index('    pub async fn dispatch(')
s=s[:i]+'''    fn flow_bound(&self, to: &str) -> bool {
        let endpoint = self.endpoint.read().unwrap_or_else(|e| e.into_inner());
        endpoint.port.is_some() && !to.is_empty() && to.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
            && endpoint.device.as_ref().and_then(|d| d.id.as_deref()) == Some(to)
            && !self.flow_route_failed.load(Ordering::Acquire)
    }

    fn flow_pick(request: &ApiRequest) -> Option<(&str, &crate::api::PlayRequest, bool)> {
        let (to, p, shuffle) = match request {
            ApiRequest::Remote { action: RemoteAction::Play, device_id: Some(id),
                play: Some(p), .. } => (id, p, false),
            ApiRequest::ShufflePlay { device_id: Some(id), play } => (id, play, true),
            _ => return None,
        };
        let uri = p.context_uri.as_deref()?;
        let id = uri.strip_prefix("spotify:playlist:").or_else(||uri.strip_prefix("spotify:album:"))?;
        if id.is_empty() || !id.bytes().all(|b| b.is_ascii_alphanumeric())
            || !p.uris.is_empty() || p.position_ms != 0
            || (p.offset_position.is_none() && p.offset_uri.is_none()) { return None; }
        Some((to.as_str(), p, shuffle))
    }

    pub(crate) async fn flow_direct(&self, request: &ApiRequest,
        session: &librespot_core::session::Session) -> Option<ApiResponse> {
        let (to, p, shuffle) = Self::flow_pick(request)?;
        if !self.flow_bound(to) || std::env::var_os("SPOTIFLOW_USE_HELPER").is_some() { return None; }
        let body = crate::sonos::command_body(RemoteAction::Play, Some(p), 0, false, "")?;
        let began = std::time::Instant::now();
        let _pick = self.flow_picks.lock().await;
        if !self.flow_bound(to) { return None; }
        let queued = began.elapsed();
        let sent = std::time::Instant::now();
        // Never repeat a possibly delivered command. Subsequent clicks can use
        // the original helper if this session cannot control the device.
        let result = tokio::time::timeout(Duration::from_secs(4),
            crate::sonos::command(session, to, &body)).await
            .unwrap_or_else(|_| Err(ApiError::Network("Connect play timed out".into())));
        if std::env::var_os("SPOTIFLOW_TIMING").is_some() {
            eprintln!("Spotiflow direct play: queued {} ms, request {} ms, accepted {}",
                queued.as_millis(), sent.elapsed().as_millis(), result.is_ok());
        }
        if result.is_err() {
            self.flow_route_failed.store(true, Ordering::Release);
        } else if shuffle && self.flow_bound(to) {
            // Preserve explicit row selection before enabling shuffle.
            if let Some(on) = crate::sonos::command_body(RemoteAction::Shuffle, None, 0, true, "") {
                let applied = tokio::time::timeout(Duration::from_secs(2),
                    crate::sonos::command(session, to, &on)).await;
                if !matches!(applied, Ok(Ok(()))) {
                    self.flow_route_failed.store(true, Ordering::Release);
                    log::warn!("Connect could not restore shuffle after selection");
                }
            }
        }
        Some(ApiResponse::Remote { action: RemoteAction::Play, result })
    }

'''+s[i:]
anchor='    fn zero_session_routes_local_context() {'
s=replace(s,anchor,'''    fn zero_session_routes_direct_pick() {
        let c = Client::default();
        let p = crate::api::PlayRequest::context("spotify:playlist:p");
        assert!(Client::flow_pick(&remote_play(p.clone())).is_none());
        assert!(Client::flow_pick(&remote(RemoteAction::Pause)).is_none());
        let pick = remote_play(p.clone().starting_at_index(17));
        let (to, selected, shuffle) = Client::flow_pick(&pick).unwrap();
        assert!(!shuffle && !c.flow_bound(to));
        c.listening(Some(1234));
        c.bind(Some(Device { id: Some(to.to_owned()), ..Default::default() }));
        assert!(c.flow_bound(to) && !c.flow_bound("phone"));
        let body = crate::sonos::command_body(RemoteAction::Play, Some(selected), 0, false, "").unwrap();
        assert_eq!(body["command"]["context"]["uri"], "spotify:playlist:p");
        assert_eq!(body["command"]["options"]["skip_to"]["track_index"], 17);
        let shuffled = ApiRequest::ShufflePlay {device_id: Some(to.to_owned()),
            play:p.starting_at_uri("spotify:track:b")};
        let (_, chosen, enabled) = Client::flow_pick(&shuffled).unwrap();
        assert!(enabled);
        let body = crate::sonos::command_body(RemoteAction::Play, Some(chosen), 0, false, "").unwrap();
        assert_eq!(body["command"]["options"]["skip_to"]["track_uri"], "spotify:track:b");
        c.flow_route_failed.store(true, Ordering::Release);
        assert!(!c.flow_bound(to));
    }

    #[test]
'''+anchor)
p.write_text(s)
edit('src/backend.rs',('                    if let Some(soloist) = soloist && let Some(response) = soloist.dispatch(&request).await {','''                    if let Some(client) = soloist.as_ref()
                        && matches!(&request, ApiRequest::Remote { action: RemoteAction::Play, play: Some(_), .. } | ApiRequest::ShufflePlay { .. })
                        && let Some(local) = engine.as_deref()
                        && same_account(&local.session().username(), api.account().as_ref())
                        && let Some(response) = client.flow_direct(&request, local.session()).await
                    {
                        return (response, Vec::new());
                    }
                    if let Some(soloist) = soloist && let Some(response) = soloist.dispatch(&request).await {'''))

# Split identity from optional profile data. Retain all account checks.
edit("src/api/client.rs",('    pub async fn me(&self) -> Result<User> {','''    pub(crate) async fn flow_identity(&self) -> Result<User> {
        #[cfg(test)]
        { self.me().await }
        #[cfg(not(test))]
        { self.get("/me", &[("flow_identity", "1".to_owned())]).await }
    }

    pub async fn me(&self) -> Result<User> {'''))
edit("src/backend.rs",
('match crate::api::client::unseen(client.me()).await {','''''' + mark('checking session identity')+'                match crate::api::client::unseen(client.flow_identity()).await {'),
('        if let Err(error) = self.api.install(source, AccountId::new(user.id.clone())) {','''        #[cfg(not(test))]
        let flow_profile = !self.signed_in;
        if let Err(error) = self.api.install(source, AccountId::new(user.id.clone())) {'''),
('''        self.finish_authorization(source);
    }

    fn finish_authorization''','''        self.finish_authorization(source);
        #[cfg(not(test))]
        if flow_profile && self.signed_in {
            self.dispatch(ApiRequest::Me);
        }
    }

    fn finish_authorization'''))
edit(d/'session.rs',('tokio::time::sleep(Duration::from_millis(50)).await;', 'tokio::time::sleep(Duration::from_millis(10)).await;'))
# Early retries only read the helper's live Connect snapshot. Failed reads
# keep the existing backoff and every request retains its in-flight guard.
p=P('src/app.rs')
s=p.read_text()
s=replace(s,'const SOLOIST_DEVICE_RETRY: Duration = Duration::from_secs(1);','''const SOLOIST_DEVICE_RETRY: Duration = Duration::from_secs(1);
fn flow_device_interval(age: Duration) -> Duration {
    match age.as_millis() {
        0..=999 => Duration::from_millis(100),
        1000..=2999 => Duration::from_millis(250),
        _ => SOLOIST_DEVICE_RETRY,
    }
}''')
s=replace(s,'                SOLOIST_DEVICE_RETRY\n            } else {','                flow_device_interval(self.soloist_status_at.elapsed())\n            } else {')
s=replace(s,'SOLOIST_DEVICE_RETRY.saturating_sub(at.elapsed())','flow_device_interval(self.soloist_status_at.elapsed()).saturating_sub(at.elapsed())')
s=replace(s,'            AuthStatus::Connected { .. } => {\n                self.sign_in_url = None;', '            AuthStatus::Connected { .. } => {\n                '+mark('account verified')+'                self.sign_in_url = None;')
s=replace(s,'            self.soloist_bound_at = Some(Instant::now());','            self.soloist_bound_at = Some(Instant::now());\n            '+mark('Soloist verified - playback ready'))
s=replace(s,'                if ready {\n                    self.devices_fetched_at = None;', '                if ready {\n                    '+mark('Soloist signed in - checking device')+'                    self.devices_fetched_at = None;')
s=replace(s,'    fn a_soloist_that_just_signed_in_is_looked_for_again_soon() {','''    fn zero_session_routes_startup_intervals() {
        for (age, wait) in [(0,100),(999,100),(1000,250),(2999,250),(3000,1000),(20000,1000)] {
            assert_eq!(flow_device_interval(Duration::from_millis(age)), Duration::from_millis(wait));
        }
    }

    #[test]
    fn zero_session_routes_startup_retry() {
        a_soloist_that_just_signed_in_is_looked_for_again_soon();
    }

    #[test]
    fn a_soloist_that_just_signed_in_is_looked_for_again_soon() {''')
# Leave manual updates alone. Give automatic checks a bounded head start delay.
s=replace(s,'    flow_native_trial: bool,','    flow_native_trial: bool,\n    flow_opened: Instant,')
s=replace(s,'            flow_native_trial: flow_native,','            flow_native_trial: flow_native,\n            flow_opened: Instant::now(),')
s=replace(s,'                .is_none_or(|at| at.elapsed() >= crate::updates::CHECK_INTERVAL)','                .map_or_else(|| self.flow_opened.elapsed() >= Duration::from_secs(12), |at| at.elapsed() >= crate::updates::CHECK_INTERVAL)')
s=replace(s,'                    .map_or(now, |at| at + crate::updates::CHECK_INTERVAL),','                    .map_or(self.flow_opened + Duration::from_secs(12), |at| at + crate::updates::CHECK_INTERVAL),')
p.write_text(s)
# Only overlap read-only work. Keep the verified rollback build if it differs.
p=P('src/soloist/mod.rs')
s=p.read_text()
a=s.index('        let trial = install::trial(&root).await;')
b=s.index('        let build = match build {',a)
lookup=s[a:b]
lookup=replace(lookup,'        let mut build = None;', '        let mut build = None;\n        let mut current = false;')
lookup=replace(lookup,'                build = Some(saved);','                current = pointer == "current.json";\n                build = Some(saved);')
s=s[:a]+s[b:]
s=replace(s,'        let root = dirs.state.join("soloist").join("builds");','')
s=replace(s,'        let key = match key {','''        let root = dirs.state.join("soloist").join("builds");
        '''+mark('Soloist preparation')+'''        let need_store = key.is_none();
        let (stored, (trial, build, current)) = tokio::join!(
            async { if need_store { Some(lease.load().await) } else { None } },
            async {
'''+lookup+'''                (trial, build, current)
            }
        );
        let key = match key {''')
s=replace(s,'stored_or_session_key(lease.load().await, session, &account)','stored_or_session_key(stored.expect("read when no new key"), session, &account)')
s=replace(s,'Some((key, root, data, name, build))','Some((key, root, data, name, build, current))')
s=replace(s,'Some((key, root, data, name, mut build))','Some((key, root, data, name, mut build, mut current))')
s=replace(s,'        let previous = install::saved(&root, "current.json").await;', '''        // The selected current binary already passed saved() in this launch.
        // A distinct fallback is still checked before launching a pending build.
        let previous = if std::mem::take(&mut current) { None }
            else { install::saved(&root, "current.json").await };''')
s=replace(s,'    let (mut child, bond) = owned::spawn(command).await.context(Failure::NotReady)?;', '    '+mark('Soloist launch')+'    let (mut child, bond) = owned::spawn(command).await.context(Failure::NotReady)?;')
s=replace(s,'        client.listening(Some(port));','        '+mark('Soloist control ready')+'        client.listening(Some(port));')
s=replace(s,'const PORT_FALLBACK: Duration = Duration::from_millis(250);','const PORT_FALLBACK: Duration = Duration::from_millis(50);')
p.write_text(s)

# Timing records only fixed labels, never credential values or device identifiers.
p=P('src/credentials.rs')
s=p.read_text()
s=replace(s,'impl Lease {','''impl Lease {
    fn flow_trace(&self, stage: &'static str) {
        if std::env::var_os("SPOTIFLOW_TIMING").is_some() {
            eprintln!("Spotiflow {} ms: credential {} {}", '''+stamp+''', self.slot.name(), stage);
        }
    }''')
s=replace(s,'    pub async fn load(&self) -> Result<Loaded, Error> {\n        self.request(true, |lease, backend| {','''    pub async fn load(&self) -> Result<Loaded, Error> {
        self.flow_trace("queued");
        let result = self.request(true, |lease, backend| {
            lease.flow_trace("worker started");''')
s=replace(s,'            let existing = backend.read(&lease.key());','''            lease.flow_trace("read started");
            let existing = backend.read(&lease.key());
            lease.flow_trace("read returned");''')
s=replace(s,'        .await\n    }\n\n    fn save_inner','''        .await;
        self.flow_trace(match &result {
            Ok(v) if v.grant.is_some() => "restored",
            Ok(_) => "absent",
            Err(Error::Timeout) => "timed out",
            Err(_) => "failed",
        });
        result
    }

    fn save_inner''')
s=replace(s,'        backend.write(&self.key(), &bytes)?;', '''        self.flow_trace("write started");
        let written = backend.write(&self.key(), &bytes);
        self.flow_trace(if written.is_ok() { "write done" } else { "write failed" });
        written?;''')
p.write_text(s)
p=P('src/soloist/mod.rs')
s=p.read_text()
for anchor,label in [
('                (trial, build, current)\n','Soloist build lookup complete'),
('        let data = account_dir(&dirs, &account);','Soloist key ready'),
('        let build = match build {','Soloist directories ready'),
('                let build = install::download(&root, &http, &|received, total| {','Soloist download started'),
('    let keep = install::kept(&root, &build).await;','Soloist housekeeping started'),
('    let mut expired_retries = 0;','Soloist housekeeping done'),
('    for file in ["ws.addr", "ws.port"] {','Soloist process preparation'),
('        reclaim(&builds, &account);','Soloist previous process check'),
('        quality::apply(&account, &prefs);','Soloist previous process check done'),
('    let bridge = if routes {','Soloist audio bridge preparation'),
('    let mut command = tokio::process::Command::new(build.path(root));','Soloist audio bridge check done')]:
    s=replace(s,anchor,'        '+mark(label)+anchor)
p.write_text(s)
p=P('src/backend.rs')
s=p.read_text()
anchor='                    if let Some(client) = soloist.as_ref()\n                        && matches!(&request, ApiRequest::Remote { action: RemoteAction::Play, play: Some(_), .. } | ApiRequest::ShufflePlay { .. })'
s=replace(s,anchor,'''                    if matches!(&request, ApiRequest::Remote { action: RemoteAction::Play, play: Some(_), .. } | ApiRequest::ShufflePlay { .. })
                        && std::env::var_os("SPOTIFLOW_TIMING").is_some()
                    {
                        if let Some(client) = soloist.as_ref() {
                            client.flow_trace_pick(&request);
                        } else { '''+mark("direct unavailable - no account-bound Soloist")+''' }
                        match engine.as_deref() {
                            None => { '''+mark("direct unavailable - no local engine")+''' }
                            Some(local) if !same_account(&local.session().username(), api.account().as_ref()) => {
                                '''+mark("direct unavailable - session account check")+'''
                            }
                            Some(_) => { '''+mark("direct session matched")+''' }
                        }
                    }
'''+anchor)
p.write_text(s)
p=P('src/soloist/protocol.rs')
s=p.read_text()
anchor='    pub(crate) async fn flow_direct(&self, request: &ApiRequest,'
s=replace(s,anchor,'''    pub(crate) fn flow_trace_pick(&self, request: &ApiRequest) {
        let reason = if std::env::var_os("SPOTIFLOW_USE_HELPER").is_some() {
            "comparison mode"
        } else if let Some((to, _, _)) = Self::flow_pick(request) {
            if self.flow_route_failed.load(Ordering::Acquire) { "previous command failed" }
            else if self.flow_bound(to) { "eligible playlist or album" }
            else { "device or control port unmatched" }
        } else {
            match request {
                ApiRequest::Remote { device_id: None, .. } | ApiRequest::ShufflePlay { device_id: None, .. } => "no target",
                ApiRequest::Remote { play: Some(p), .. } | ApiRequest::ShufflePlay { play: p, .. } => {
                    if !p.uris.is_empty() { "explicit track list" }
                    else if p.position_ms != 0 { "nonzero position" }
                    else if p.offset_position.is_none() && p.offset_uri.is_none() { "no offset" }
                    else { "other context" }
                }
                _ => "other request",
            }
        };
        eprintln!("Spotiflow {} ms: direct pick - {}", '''+stamp+''', reason);
    }

'''+anchor)
s=replace(s,'        let body = crate::sonos::command_body(RemoteAction::Play, Some(p), 0, false, "")?;', '''        let Some(body) = crate::sonos::command_body(RemoteAction::Play, Some(p), 0, false, "") else {
            '''+mark("direct unavailable - command unsupported")+'''            return None;
        };''')
s=replace(s,'        if !self.flow_bound(to) { return None; }','''        if !self.flow_bound(to) {
            '''+mark("direct unavailable - binding changed while queued")+'''            return None;
        }''')
p.write_text(s)

# Give explicit picks priority over new home and metadata reads for one
# short window. Do not hold up control, state, searches or foreground albums.
p=P('src/soloist/protocol.rs')
s=p.read_text()
s=replace(s,'    flow_picks: Arc<tokio::sync::Mutex<()>>,','''    flow_picks: Arc<tokio::sync::Mutex<()>>,
    flow_priority: Arc<std::sync::Mutex<Option<std::time::Instant>>>,''')
a='    pub(crate) async fn flow_direct(&self, request: &ApiRequest,'
s=replace(s,a,'''    fn flow_remaining(since: Option<std::time::Instant>, now: std::time::Instant) -> Duration {
        since.map_or(Duration::ZERO, |start| Duration::from_millis(300)
            .saturating_sub(now.saturating_duration_since(start)))
    }

    pub(crate) fn flow_priority_for(&self, request: &ApiRequest) -> Duration {
        if let Some((to, _, _)) = Self::flow_pick(request) {
            if self.flow_bound(to) {
                *self.flow_priority.lock().unwrap_or_else(|e| e.into_inner()) = Some(std::time::Instant::now());
            }
            return Duration::ZERO;
        }
        if !matches!(request, ApiRequest::RecentlyPlayed { .. } | ApiRequest::TopTracks { .. }
            | ApiRequest::TopArtists { .. } | ApiRequest::Recommendations { .. }
            | ApiRequest::MadeForYou { .. } | ApiRequest::NewReleases { .. }
            | ApiRequest::NewReleaseTracks { .. } | ApiRequest::PlaylistCover { .. }
            | ApiRequest::PlaylistSample { .. }) { return Duration::ZERO; }
        let since = *self.flow_priority.lock().unwrap_or_else(|e| e.into_inner());
        Self::flow_remaining(since, std::time::Instant::now())
    }

'''+a)
a='    fn zero_session_routes_direct_pick() {'
s=replace(s,a,'''    fn zero_session_routes_priority_window() {
        let t = std::time::Instant::now();
        assert_eq!(Client::flow_remaining(None, t), Duration::ZERO);
        assert_eq!(Client::flow_remaining(Some(t), t + Duration::from_millis(190)), Duration::from_millis(110));
        assert_eq!(Client::flow_remaining(Some(t), t + Duration::from_secs(1)), Duration::ZERO);
    }

    #[test]
'''+a)
p.write_text(s)
p=P('src/backend.rs')
s=p.read_text()
a='        let engine = self.engine.clone();\n        let commands = self.commands.clone();\n        let mut session = self.session.subscribe();'
s=replace(s,a,a+'''
        let flow_delay = soloist.as_ref().map(|client| client.flow_priority_for(&request)).unwrap_or_default();''')
a='                    if matches!(&request, ApiRequest::Remote { action: RemoteAction::Play, play: Some(_), .. } | ApiRequest::ShufflePlay { .. })\n                        && std::env::var_os("SPOTIFLOW_TIMING").is_some()'
s=replace(s,a,'''                    if !flow_delay.is_zero() {
                        tokio::time::sleep(flow_delay).await;
                    }
'''+a)
p.write_text(s)
p=P('src/soloist/mod.rs')
s=p.read_text()
s=replace(s,'        let mut pending_change = false;', '''        let mut pending_change = false;
        let mut flow_buffering = false;''')
a='                        if matches!(kind, "playback_state" | "playback_changed") {'
s=replace(s,a,'''                        let mut flow_started = false;
'''+a+'''
                            match message["status"].as_str() {
                                Some("buffering") => flow_buffering = true,
                                Some("playing") => flow_started = std::mem::take(&mut flow_buffering),
                                Some("idle" | "paused") => flow_buffering = false,
                                _ => {}
                            }''')
s=replace(s,'if matches!(kind, "track_changed" | "playback_changed" |','if flow_started || matches!(kind, "track_changed" | "playback_changed" |')
s=replace(s,'if kind == "track_changed" || changed.elapsed() >= Duration::from_millis(400) {','if flow_started || kind == "track_changed" || changed.elapsed() >= Duration::from_millis(400) {')
s=replace(s,'            (watch.notify)(Update::Stream(Some(stream)));','            '+mark("Soloist stream format identified")+'            (watch.notify)(Update::Stream(Some(stream)));')
p.write_text(s)

# Keep on-disk entries and the source playlist. Only trim reproducible UI data.
p=P('src/images.rs')
s=p.read_text()
s=replace(s,'const HELD_BYTES: usize = 64 * 1024 * 1024;', '''const HELD_BYTES: usize = 64 * 1024 * 1024;
const FLOW_ART_TARGET: usize = 24 * 1024 * 1024;
const FLOW_ART_BATCH: u64 = 8 * 1024 * 1024;

fn flow_art_limit(held: &[(String, Instant, usize)]) -> usize {
    // Measure from the latest use, so an idle window keeps its visible art.
    let Some(newest) = held.iter().map(|x| x.1).max() else { return FLOW_ART_TARGET };
    let active = held.iter().filter(|x| newest.saturating_duration_since(x.1)
        <= Duration::from_millis(600)).map(|x| x.2).sum::<usize>();
    active.clamp(FLOW_ART_TARGET, HELD_BYTES)
}

fn flow_art_delay(until: Option<Instant>, now: Instant) -> Duration {
    until.map_or(Duration::ZERO, |end| end.saturating_duration_since(now))
}''')
s=replace(s,'struct Inner {','''struct Inner {
    new_art: AtomicU64,
    downloads: tokio::sync::Semaphore,
    soft_jobs: tokio::sync::Semaphore,
    yield_art_until: Mutex<Option<Instant>>,''')
s=replace(s,'            inner: Arc::new(Inner {','''            inner: Arc::new(Inner {
                new_art: AtomicU64::new(0),
                downloads: tokio::sync::Semaphore::new(6),
                soft_jobs: tokio::sync::Semaphore::new(2),
                yield_art_until: Mutex::new(None),''')
s=replace(s,'impl ArtLoader {','''impl ArtLoader {
    pub(crate) fn flow_prioritize_play(&self) {
        *self.inner.yield_art_until.lock().unwrap_or_else(|p| p.into_inner()) =
            Some(Instant::now() + Duration::from_millis(450));
    }
    pub(crate) fn flow_art_due(&self) -> bool {
        self.inner.new_art.load(Ordering::Relaxed) >= FLOW_ART_BATCH
    }''')
s=replace(s,'        textures.entry(url.to_string()).or_default().insert(','''        self.inner.new_art.fetch_add(texture_bytes(width, height) as u64, Ordering::Relaxed);
        textures.entry(url.to_string()).or_default().insert(''')
s=replace(s,'    pub fn evict(&self, ctx: &egui::Context) {','''    pub fn evict(&self, ctx: &egui::Context) {
        self.inner.new_art.swap(0, Ordering::Relaxed);''')
s=replace(s,'                        held.push((url.clone(), *last_used, *retained + scaled));','''                        let latest = textures.get(url)
                            .and_then(|copies| copies.values().map(|c| c.painted).max())
                            .map_or(*last_used, |at| at.max(*last_used));
                        held.push((url.clone(), latest, *retained + scaled));''')
s=replace(s,'            failed.extend(over_budget(held, HELD_BYTES));','''            let budget = flow_art_limit(&held);
            if std::env::var_os("SPOTIFLOW_TIMING").is_some() {
                let total = held.iter().map(|x| x.2).sum::<usize>();
                eprintln!("Spotiflow art: {} KiB before trim, target {} KiB, {} entries",
                    total / 1024, budget / 1024, held.len());
            }
            failed.extend(over_budget(held, budget));''')
s=replace(s,'                let discarded = self.discarded(url);','''                // This branch only runs on a disk miss. Never delay playback
                // or wait on the UI thread. Existing transfers may finish.
                let _slot = self.downloads.acquire().await.map_err(|e| e.to_string())?;
                let until = *self.yield_art_until.lock().unwrap_or_else(|p| p.into_inner());
                let delay = flow_art_delay(until, Instant::now());
                if !delay.is_zero() { tokio::time::sleep(delay).await; }
                let discarded = self.discarded(url);''')
# Keep the existing safety cap when a large grid is visible. Trim only
# older blurred copies after new results arrive, never on each frame.
a='                let texture =\n                    ctx.load_texture("softened-cover", image, egui::TextureOptions::LINEAR);'
s=replace(s,a,"""                if self.textures.len() >= 32 {
                    let now = Instant::now();
                    self.textures.retain(|_, cover|
                        now.saturating_duration_since(cover.last_used) < Duration::from_secs(3));
                }
"""+a)
s=replace(s,'            let result = match inner.fetch(&ready_uri).await {','''            // Limit transient full-size decodes as well as retained thumbnails.
            let _job = inner.soft_jobs.acquire().await.expect("private semaphore stays open");
            let result = match inner.fetch(&ready_uri).await {''')
a='    fn large_covers_evict_using_texture_sizes() {'
s=replace(s,a,'''    fn zero_session_routes_art_budget() {
        let t = Instant::now();
        let mib = 1024 * 1024;
        let old = t;
        let current = t + Duration::from_secs(2);
        let mut held = vec![("old".into(), old, 22*mib), ("current".into(), current, 20*mib)];
        assert_eq!(flow_art_limit(&held), 24*mib);
        held.push(("current2".into(), current, 16*mib));
        let budget = flow_art_limit(&held);
        assert_eq!(budget, 36*mib);
        assert_eq!(over_budget(held.clone(), budget), vec!["old"]);
        held.push(("more".into(), current, 35*mib));
        assert_eq!(flow_art_limit(&held), HELD_BYTES);
        assert_eq!(flow_art_limit(&[]), FLOW_ART_TARGET);
        assert!(flow_art_delay(None, current).is_zero());
        assert!(flow_art_delay(Some(old), current).is_zero());
        assert_eq!(flow_art_delay(Some(current), old), Duration::from_secs(2));
    }

    #[test]
'''+a)
p.write_text(s)
p=P('src/app.rs')
s=p.read_text()
s=replace(s,'    fn set_play_pending(&mut self, keys: Vec<String>) {','''    fn set_play_pending(&mut self, keys: Vec<String>) {
        self.backend.art().flow_prioritize_play();''')
s=replace(s,'            self.eviction_owed = true;','''            self.eviction_owed = true;
            if self.backend.art().flow_art_due() && !self.flow_row_starting() {
                self.backend.art().evict(ctx);
            }''')
s=replace(s,'        self.retain_table_rows(&current);','''        self.retain_table_rows(&current);
        // Trim only large inactive row copies. Keep the playlist data,
        // current table and queue, and leave the disk cache alone.
        self.table_rows.retain(|page, rows| page == &current || rows.retained_bytes() <= 2 * 1024 * 1024);
        if std::env::var_os("SPOTIFLOW_TIMING").is_some() {
            eprintln!("Spotiflow rows: {} KiB retained", self.table_rows_retained_bytes()/1024);
        }''')
p.write_text(s)

p=P("src/updates.rs")
s=p.read_text()
i=s.index("pub fn install_kept(")
j=s.index("\n}",i)
s=s[:s.index("{",i)]+"{\n    let _ = (automatic, newest_run, arguments);\n    false"+s[j:]
p.write_text(s.replace("crmne/spotifast","tlt1111/Spotiflow"))
p=P("src/ui/settings.rs")
s=p.read_text().replace("Downloads new releases in the background and installs them the next time Spotifast starts.","Builds stable releases locally. Restart after a successful update. Logs in ~/Library/Logs/Spotiflow.")
p.write_text(s)

END_FILE
python3 "$work/change.py" "$sat" "$work"
python3 - "$sat" <<'PY'
import os,sys,re
from pathlib import Path
root=Path.home()/'Library/Caches/me.paolino.spotifast/playlists'
ids=[p.name for p in root.glob('*') if p.is_dir() and re.fullmatch(r'[a-zA-Z0-9_.-]+',p.name) and not p.name.startswith('.')]
expected=os.environ.get('SPOTIFAST_ACCOUNT') or (ids[0] if len(ids)==1 else '')
if not expected or expected not in ids:
    sys.exit("Need one recognized Spotifast account. Set SPOTIFAST_ACCOUNT to your Spotify username from the playlists cache.")
(Path(sys.argv[1])/'src/infra/spotify/zero-account.txt').write_text(expected)
PY
echo "Replaced Spotifast's production send_body. Account check enabled."

[[ "$(uname -s)" == Darwin ]] || { echo "Run on your Mac."; exit 1; }
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-4}"

export CARGO_TARGET_DIR="$HOME/Library/Caches/spotifast-zero-helper"
(
  cd "$sat"
  cargo build --locked --release --no-default-features --features streaming --bin session-helper
)
helper="$CARGO_TARGET_DIR/release/session-helper"
export CARGO_TARGET_DIR="$HOME/Library/Caches/spotifast-zero-client"
ZERO_TEST_HELPER="$helper" cargo test --release --locked --lib zero_session_routes
cargo build --release --locked --bin spotifast
app="$work/Spotiflow.app"
bash packaging/macos/bundle.sh "$CARGO_TARGET_DIR/release/spotifast" "$app" "$version"
identity=-
if security find-identity -v -p codesigning | grep -F '"Spotifast Local Signing"' >/dev/null; then
  identity="Spotifast Local Signing"
fi
if [[ -d "$dest" ]]; then
  prev=$(codesign -d -r- "$dest" 2>&1 | sed -n 's/^designated => //p')
  if [[ "$prev" == *"certificate leaf"* && "$identity" == "-" ]]; then
    echo "Your previous signing identity is unavailable. Keeping your signed app."
    exit 1
  fi
fi
cp "$helper" "$app/Contents/MacOS/session-helper"
codesign --force --sign "$identity" "$app/Contents/MacOS/session-helper"
resources="$app/Contents/Resources"
cp "$work/Spotiflow.sh" "$resources/"
echo "$version" > "$resources/flow-version"
touch "$resources/flow-native"
for key in CFBundleName CFBundleDisplayName; do
  /usr/libexec/PlistBuddy -c "Set :$key Spotiflow" "$app/Contents/Info.plist" || /usr/libexec/PlistBuddy -c "Add :$key string Spotiflow" "$app/Contents/Info.plist"
done
codesign --force --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
if [[ "${prev:-}" == *"certificate leaf"* ]]; then
  codesign --verify -R="$prev" "$app" || { echo "Signing certificate or identifier changed. Keeping your current app."; exit 1; }
fi
if [[ -e "$dest" ]]; then
  test -f "$dest/Contents/Resources/flow-version"
  echo "$app" > "$state/next-backup"
  swap "$app" "$dest"
  mv "$state/next-backup" "$state/previous"
else
  mv "$app" "$dest"
fi
rm -f "$state/failed-$version"
notify "Spotiflow $version ready. Quit and reopen to use it."
if [[ "$mode" == install ]]; then open -R "$dest"; fi
