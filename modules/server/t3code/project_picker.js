// T3's own command exchanges the one-time code and saves the connection.
// Only a non-secret receipt goes in our storage, one per browser and project.
function matrixProjectPicker(connectPairing) {
  if (matrixProjectPicker.mounted) return connectPairing;
  matrixProjectPicker.mounted = true;
  setTimeout(() => {
    const host = document.createElement("div");
    const root = host.attachShadow({mode: "open"});
    root.innerHTML = `
      <style>
        :host {color-scheme:light dark;font:14px system-ui}
        button,input,select {font:inherit;color:inherit;background:Canvas;border:1px solid #8886;border-radius:8px;padding:7px 10px}
        button {cursor:pointer} button:hover {background:color-mix(in srgb,CanvasText 10%,Canvas)}
        button:disabled {opacity:.6;cursor:wait}
        #toggle {position:fixed;right:12px;bottom:12px;z-index:1000;box-shadow:0 2px 10px #0002;font-size:12px}
        dialog {width:min(650px,88vw);max-height:80dvh;border:1px solid #8886;border-radius:16px;padding:16px;background:Canvas;color:CanvasText}
        dialog::backdrop {background:#0006}
        header,nav,article {display:flex;gap:8px;align-items:center}
        header strong,input,article span {flex:1;min-width:0;overflow-wrap:anywhere}
        header strong {font-size:18px} nav {flex-wrap:wrap;margin:14px 0}
        section {max-height:50dvh;overflow:auto} h3 {font-size:14px;margin:16px 0 4px}
        article {padding:7px 0;border-top:1px solid #8883} article button,small {font-size:12px}
        small {opacity:.8} .ready {color:light-dark(#087348,#6bdea5)}
        .checks {display:block;margin-top:4px;line-height:1.5}
        .warning {color:light-dark(#9c4107,#ffac67)}
        p {font-size:13px;line-height:1.45} #message {min-height:1em}
      </style>
      <button id="toggle">Project shells</button>
      <dialog aria-label="Project shells">
        <header><strong>Project shells</strong><button id="refresh">Refresh</button><button id="close">Close</button></header>
        <nav><input type="search" placeholder="Find a project" aria-label="Filter projects">
        <select aria-label="Machine"><option value="">All machines</option></select>
        <label><input type="checkbox"> Running</label></nav>
        <small id="offline"></small>
        <section></section>
        <p id="message" role="status"></p>
        <small>All branches share this project's shell. T3 starts in the project folder.</small>
      </dialog>`;
    document.body.append(host);
    const get = selector => root.querySelector(selector);
    const dialog = get("dialog"), message = get("#message"), select = get("select");
    const search = get("input"), running = get("[type=checkbox]"), list = get("section");
    let machines = [], loading = false;
    const pending = new Set(), retry = new Map(), saved = new Map();
    const key = row => "matrix.shell." + JSON.stringify([row.host, row.path]);
    function linked(row) {
      let receipt = saved.get(key(row));
      try { receipt ||= localStorage.getItem(key(row)); } catch {}
      // Version one stored only a flag. A fresh environment can now be
      // recognized even when a folder was reused on the same machine.
      return !!receipt && (!row.checks?.environmentId || receipt === row.checks.environmentId);
    }
    async function api(body) {
      const response = await fetch("/matrix-shells", {
        method:"POST", headers:{"Content-Type":"application/json"},
        credentials:"same-origin", body:JSON.stringify(body)
      });
      if (!response.ok) throw Error(response.status === 403 ?
        "This browser needs full access to the shared T3 environment." : "Could not reach the project launcher.");
      return response.json();
    }
    function render() {
      const scroll = list.scrollTop;
      list.replaceChildren();
      let count = 0;
      for (const machine of machines) {
        if (machine.offline) continue;
        let heading;
        for (const row of machine.folders) {
          if (row.phase === "Ready") count++;
          if ((select.value && machine.host !== select.value) ||
              (running.checked && row.phase !== "Ready") ||
              !row.path.toLowerCase().includes(search.value.toLowerCase())) continue;
          if (!heading) {
            heading = document.createElement("h3");
            heading.textContent = machine.host;
            list.append(heading);
          }
          const line = document.createElement("article"), name = document.createElement("span");
          const status = document.createElement("small"), action = document.createElement("button");
          name.textContent = row.path;
          if (row.online) {
            const details = document.createElement("small");
            const checks = row.checks;
            details.className = "checks";
            if (checks) {
              const state = value => value == null ? "off" : value ? "OK" : "failed";
              details.textContent = "T3 " + state(checks.t3) + " · GitHub " + state(checks.github) +
                " · GitLab " + state(checks.gitlab) + " · Android " + checks.android;
              if (!checks.t3 || checks.github === false || checks.gitlab === false ||
                  ["unavailable","not ready"].includes(checks.android)) details.classList.add("warning");
            } else details.textContent = "Checking connections…";
            name.append(details);
          }
          if (running.checked && row.terminals?.length) {
            const sessions = document.createElement("small");
            sessions.textContent = row.terminals.join(" · ");
            name.append(document.createElement("br"), sessions);
          }
          status.textContent = row.restart ? "Settings changed" : row.checks?.t3 === false ? "Unreachable" : row.phase;
          if (row.checks?.t3) status.className = "ready";
          action.disabled = row.restart || pending.has(key(row)) || row.phase === "Offline";
          action.textContent = row.restart ? "Run pm shell stop on host" : pending.has(key(row)) ? "Connecting…" :
            row.phase === "New" ? "Create" : !row.online ? "Start" : linked(row) ? "Reconnect" : "Connect";
          action.onclick = () => connect(row);
          line.append(name, status, action);
          list.append(line);
        }
      }
      if (!list.childElementCount) list.textContent = "No matching projects.";
      list.scrollTop = scroll;
      get("#toggle").textContent = "Project shells · " + count;
    }
    async function connect(row, automatic = false) {
      if (pending.has(key(row))) return;
      pending.add(key(row));
      const id = key(row);
      render();
      const label = row.host + " / " + row.path;
      message.textContent = "Connecting to " + label + "…";
      try {
        const action = automatic ? "pair-running" : "connect";
        const pairing = await api({action, host:row.host, path:row.path});
        const result = await connectPairing(pairing);
        if (result._tag !== "Success") throw Error("Connection failed. Check the selected machine and retry.");
        retry.delete(id);
        saved.set(id, pairing.expectedEnvironmentId);
        try { localStorage.setItem(id, pairing.expectedEnvironmentId); } catch {}
        row.phase = "Ready";
        row.online = true;
        message.textContent = label + " is available in T3. Find it under Filter threads by project.";
      } catch (error) {
        const delay = Math.min(300000, (retry.get(id)?.delay ?? 7500) * 2);
        retry.set(id, {delay, after: Date.now() + delay});
        message.textContent = label + " — " + error.message +
          (row.online && !linked(row) ? " Retrying automatically." : "");
      } finally {
        pending.delete(key(row));
        render();
      }
    }
    async function refresh() {
      if (loading || document.hidden) return;
      loading = true;
      try {
        machines = await api({action:dialog.open && running.checked ? "running" : "list"});
        for (const machine of machines) {
          if (![...select.options].some(o => o.value === machine.host)) select.add(new Option(machine.host,machine.host));
        }
        const offline = machines.filter(m => m.offline).map(m => m.host);
        get("#offline").textContent = offline.length ? "Unavailable machines — " + offline.join(", ") : "";
        render();
        for (const row of machines.flatMap(m => m.folders)) {
          if (row.online && row.checks?.t3 !== false && !linked(row) &&
              Date.now() >= (retry.get(key(row))?.after ?? 0)) await connect(row, true);
        }
      } catch (error) {
        message.textContent = error.message;
      } finally { loading = false; }
    }
    get("#toggle").onclick = () => { dialog.showModal(); refresh(); };
    get("#close").onclick = () => dialog.close();
    get("#refresh").onclick = refresh;
    search.oninput = select.onchange = render;
    running.onchange = () => { render(); refresh(); };
    document.addEventListener("visibilitychange", refresh);
    setInterval(refresh, 15000);
    refresh();
  }, 0);
  return connectPairing;
}
