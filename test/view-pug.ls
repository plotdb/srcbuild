require! <[fs path assert pug fs-extra]>
{test} = require 'node:test'
viewengine = require '../src/view/pug'
{quiet, tmpdir, write, touch} = require './aux'

# see test/pug.ls: fixtures avoid `doctype` so lib.pug is not injected.
mk = (root, env = \development) ->
  engine = viewengine {
    base: root, logger: (quiet <<< {debug: ->}), srcdir: 'src/pug', desdir: 'static', viewdir: '.view'
  }
  return (src) -> new Promise (res, rej) ->
    engine src, {
      settings: {env, 'view cache': env != \development}
      basedir: path.join(root, 'src/pug')
    }, (e, html) -> if e => rej e else res html

layout = (root) ->
  write root, {
    'src/pug/base.pug': 'div\n  block body\n'
    'src/pug/index.pug': 'extends base.pug\nblock body\n  p one\n'
  }

test 'a page is re-rendered when only the layout it extends changed', ->
  root = layout tmpdir!
  render = mk root
  src = path.join(root, 'src/pug/index.pug')
  Promise.resolve!
    .then -> render src
    .then (html) ->
      assert.ok ~html.index-of('<div>'), "layout applied: #html"
      # only the layout moves. index.pug's own mtime stays where it was, which is what
      # used to leave the precompiled view in place.
      write root, {'src/pug/base.pug': 'section\n  block body\n'}
      touch path.join(root, 'src/pug/base.pug')
      render src
    .then (html) ->
      assert.ok ~html.index-of('<section>'), "layout change must show up: #html"

test 'a dependency change is ignored when not in development', ->
  root = layout tmpdir!
  render = mk root, \production
  src = path.join(root, 'src/pug/index.pug')
  Promise.resolve!
    .then -> render src
    .then ->
      write root, {'src/pug/base.pug': 'section\n  block body\n'}
      touch path.join(root, 'src/pug/base.pug')
      render src
    .then (html) ->
      assert.ok ~html.index-of('<div>'), "production keeps serving the built view: #html"

# a deploy that keeps `static` / `.view` out of version control points them at
# `.release/<id>/` and swaps the symlink. node caches the request string -> resolved
# filename, so clearing `require.cache` after a swap used to reload the file in the
# previous release: the page came from the old release while the manifest beside it
# was already the new one.
test 'a swapped view symlink serves the new release, not the previous one', ->
  root = tmpdir!
  render = mk root, \production
  src = path.join(root, 'src/pug/index.pug')
  write root, {'src/pug/index.pug': 'p v1\n'}
  release = (id, v) ->
    d = path.join(root, ".release/#id/.view")
    fs-extra.ensure-dir-sync d
    fn = path.join(d, 'index.js')
    js = pug.compile-client "p #v", {compileDebug: false}
    fs.write-file-sync fn, " (function() { #js; module.exports = template; })() "
    # the built view must look newer than the source, or it is rebuilt from pug and
    # the stale-module path is never reached.
    touch fn
  swap = (id) ->
    lnk = path.join(root, '.view')
    fs.symlink-sync path.join(root, ".release/#id/.view"), "#lnk.tmp"
    fs.rename-sync "#lnk.tmp", lnk
  release \r1, \v1
  release \r2, \v2
  swap \r1
  Promise.resolve!
    .then -> render src
    .then (html) ->
      assert.ok ~html.index-of('<p>v1</p>'), "first release: #html"
      swap \r2
      render src
    .then (html) ->
      assert.ok ~html.index-of('<p>v2</p>'), "after the swap the new release must be served: #html"
      # rollback: the entry left behind for r1 is the one that must come back.
      swap \r1
      render src
    .then (html) ->
      assert.ok ~html.index-of('<p>v1</p>'), "rollback must serve the old release again: #html"
