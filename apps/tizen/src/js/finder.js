'use strict';
// Looks for TVMaster on the home network. Routers hand out new addresses now and then, and typing one
// with a TV remote is no fun: ask every address beside the ones we know "are you TVMaster?".
const Finder = (() => {
  const AT_ONCE = 24;
  let job = null;

  // The other addresses on the same home network (and port) as the ones we know, nearest first.
  // Only number addresses can be searched around; a name like tv.local is left alone.
  function candidates(known) {
    const out = [];
    const seen = {};
    known.forEach((u) => {
      const m = /^(https?:\/\/)(\d+\.\d+\.\d+)\.(\d+)(:\d+)?/i.exec(u || '');
      if (!m) return;
      const last = +m[3];
      for (let d = 0; d < 255; d++) {
        [last - d, last + d].forEach((n) => {
          if (n < 1 || n > 254) return;
          const url = m[1] + m[2] + '.' + n + (m[4] || '');
          if (!seen[url]) { seen[url] = true; out.push(url); }
        });
      }
    });
    return out;
  }

  // The address of the first TVMaster that answers, or null.
  function find() {
    if (job) return job;
    job = (async () => {
      const list = candidates([Cfg.get('server'), Cfg.builtIn()]);
      let next = 0;
      let found = null;
      const worker = async () => {
        while (!found && next < list.length) {
          const url = list[next++];
          try { await Api.probe(url, '', 1500); found = found || url; } catch (e) { /* not this one */ }
        }
      };
      const workers = [];
      for (let i = 0; i < AT_ONCE; i++) workers.push(worker());
      await Promise.all(workers);
      return found;
    })();
    job.then(() => { job = null; }, () => { job = null; });
    return job;
  }

  return { find, candidates };
})();
