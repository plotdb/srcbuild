require! <[fs fs-extra path pug]>
pugbuild = require "../ext/pug"
reload = require("require-reload")(require)
fsp = fs.promises

pug-view-engine = (options) ->
  opt = options{logger, i18n, viewdir, srcdir, desdir, base, filters, store}
  for k,v of opt => if !(v?) => delete opt[k]
  # the view engine only needs `map` and `get-extapi`; it has no watcher and no store.
  # without this it runs a second full init scan and rebuilds the whole pug tree in
  # parallel with the real builder, and whichever finishes last wins the output.
  builder = new pugbuild {init-scan: false} <<< opt
  extapi = builder.get-extapi!
  logger = options.logger
  # pugcache[file] = cache information for `file`. each info contains
  #  - `js` - module ( in js ) loaded from precompiled js files. null if precompiled js is not available.
  #  - `buf` - source from pug file. will only be filled if precompiled js is not found in the first rendering.
  #  - `mtime` - modifiedtime for this info ( depends on source of `js` or `buf` )
  pugcache = {}
  # depcache[src] = files `src` pulls in via extends / include, as pug resolved them.
  # dropped whenever `src` is rebuilt, since the rebuild may have changed the list.
  depcache = {}
  # a page's own mtime never moves when only the file it extends was edited, and the
  # watcher cannot cover that: `is-supported` only accepts pug under `srcdir`, so
  # anything outside it ( `user/template/<board>/view/...` ) is never in the dependency
  # graph. fold the dependencies' mtimes in here instead.
  deps-mtime = (src) ->
    if !depcache[src] => depcache[src] = try builder.get-dependencies(src) catch e then []
    depcache[src].reduce ((p, f) -> Math.max p, (try +fs.stat-sync(f).mtime catch e then 0)), 0
  log = (f, opt, t, type, cache) ->
    logger.debug "#{f.replace(opt.basedir,'')} served in #{t}ms (#type#{if cache =>' cached' else ''})"

  return (src, opt, cb) ->
    lc = {is-cached: false}
    if opt.settings.env == \development => lc.dev = true
    # we invalidate by mtime below, so express' `view cache` only decides whether the
    # in-process cache is consulted at all - which is exactly what it is for.
    lc.use-cache = !!opt.settings['view cache']
    intl = if opt.i18n => path.join("intl", opt._locals.language) else ''
    {src, desv, desh} = builder.map(src, '')
    start-time = Date.now!
    # try if precompiled pug js file available
    try
      # ( `+` converts mtime to timestamp )
      mtime-src = +fs.stat-sync(src).mtime
      # dev only: the list costs a parse of the whole extends chain, once per page.
      # in production nothing changes under a running server, so it buys nothing.
      if lc.dev => mtime-src = Math.max mtime-src, deps-mtime(src)
      mtime = +fs.stat-sync(desv).mtime
      # src file is newer - we should rebuild precompiled js
      if !(mtime?) or mtime-src - mtime > 0 => throw new Error("src dirty")
      # `viewdir` may be a symlink that a deploy swaps to a new release. node caches
      # request string -> resolved filename in `Module._pathCache`, so after the swap
      # `require.resolve(desv)` still names the file in the previous release - clearing
      # `require.cache` for it and requiring again reloads the very same file, and the
      # page is served from the old release while the manifest beside it is the new one.
      # resolve the link ourselves and key everything on the real path, so each release
      # is its own entry and a rollback finds the one it left behind.
      rdesv = fs.realpath-sync desv
      # true if js is not reloaded, instead loaded directly from pugcache
      # reload pug from file to cache if:
      #  - cache is explicitly disabled ( !lc.use-cache )
      #  - not cached yet before ( !pugcache[rdesv] )
      #  - cache is older than file ( mtime - pugcache[rdesv].mtime )
      if !lc.use-cache or !pugcache[rdesv] or (mtime - pugcache[rdesv].mtime) > 0 =>
        ret = pugcache[rdesv] = {js: reload(rdesv), mtime}
      else 
        lc.is-cached = true
        ret = pugcache[rdesv]
      # js not available: no precompiled js. we have to render directly from source pug file.
      # cache with js - it's from pug cache. just escape to catch block
      if !ret.js => throw new Error('')
      ret = ret.js({} <<< opt <<< {
        filename: src, basedir: opt.basedir, doctype: \html, compileDebug: false
      } <<< extapi)
      if lc.dev => log src, opt, (Date.now! - start-time), \precompiled, lc.is-cached
      cb null, ret
    # precompiled pug js not available. compile from pug directly instead.
    catch e
      Promise.resolve!
        .then ->
          lc.mtime = mtime-src
          # see comment above for explanation
          if !lc.use-cache or !pugcache[src] or !(pugcache[src].mtime?) or (lc.mtime - pugcache[src].mtime > 0) =>
            fsp.read-file src .then (buf) -> pugcache[src] = {buf}
          else Promise.resolve pugcache[src]
        .then (obj) ->
          # only if mtime is set ( not fresh ) and we explicitly ask for want cache, will cache be true.
          if !(lc.is-cached = (obj.mtime? and lc.use-cache)) => obj.mtime = lc.mtime
          ret = pug.compileClient(
            obj.buf,
            {} <<< opt <<< {filename: src, basedir: opt.basedir, doctype: \html, compileDebug: false} <<< extapi
          )
          ret = """ (function() { #ret; module.exports = template; })() """
          fs-extra.ensure-dir path.dirname(desv)
            .then -> fsp.write-file desv, ret
            .then -> delete depcache[src]
        .then ->
          # see the note above: resolve the link now that the file is there, and cache
          # under the real path.
          rdesv := fs.realpath-sync desv
          pugcache{}[rdesv] <<< {js: reload(rdesv), mtime: lc.mtime}
        .then ->
          # pass extapi ( i18n, intlbase, ... ) as in the precompiled branch above; otherwise the first render after a rebuild lacks them
          ret = pugcache[rdesv].js({} <<< opt <<< {
            filename: src, basedir: opt.basedir, doctype: \html, compileDebug: false
          } <<< extapi)
          if lc.dev => log src, opt, (Date.now! - start-time), 'from pug', lc.is-cached
          cb null, ret
        .catch (err) ->
          err <<< {id: 1033, name: \lderror, log: true}
          cb err, null

module.exports = pug-view-engine
