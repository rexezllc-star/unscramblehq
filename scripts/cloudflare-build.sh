#!/usr/bin/env bash
set -euo pipefail
# Static-first deployment: preserve generated Next.js pages, serve dictionary
# and pattern routes using precomputed data instead of server-side Next.js.
# Cloudflare Workers Free, no R2, KV, or other paid bindings.
npm install --no-save --package-lock=false wrangler@4.177.0 esbuild
export NEXT_TELEMETRY_DISABLED=1
if [[ -f .next/server/app/index.html && -f .next/server/app/5-letter-words.html && -f .next/BUILD_ID ]] && git diff --quiet 21b04b65c1b65b7f9b388d5c8d68f897548eee0f HEAD -- . ':!scripts/cloudflare-build.sh'; then
  echo "Reusing previously compiled application pages (only hosting script changed)"
else
  npm run build
fi
rm -rf .cf-assets
mkdir -p .cf-assets/_next/static
cp -a .next/static/. .cf-assets/_next/static/
cp -a public/. .cf-assets/
cat > scripts/.cf-generate.ts <<'EOF'
import { PRODUCTION_WORDS } from '../data/dictionary/words'
import { getRankedPatternRoutes } from '../lib/patternGenerator'
import { mkdirSync, readdirSync, copyFileSync, writeFileSync, statSync } from 'node:fs'
import { join, dirname } from 'node:path'
const out = '.cf-assets'
const write = (p:string, v:string) => { const f=join(out,p); mkdirSync(dirname(f),{recursive:true}); writeFileSync(f,v) }
function hash(s:string) { let h=2166136261; for (const c of s) h=Math.imul(h^c.charCodeAt(0),16777619); return (h>>>0)%256 }
function copyPages(dir:string, base='') {
  for (const ent of readdirSync(dir,{withFileTypes:true})) {
    const rel=join(base,ent.name), src=join(dir,ent.name)
    if (ent.isDirectory()) { if(!ent.name.includes('[') && !ent.name.startsWith('_') && !ent.name.endsWith('.segments')) copyPages(src,rel); continue }
    if (!/\.(html|rsc|body)$/.test(ent.name)) continue
    const target=join(out,rel.replace(/\.body$/,'')); mkdirSync(dirname(target),{recursive:true}); copyFileSync(src,target)
  }
}
copyPages('.next/server/app')
const words = new Map<string,string>()
for (const e of PRODUCTION_WORDS) { const w=e.word.trim().toLowerCase(); if(/^[a-z]+$/.test(w)) words.set(w,e.definition||'') }
const d=Array.from({length:256},()=>Object.create(null)), a=Array.from({length:256},()=>Object.create(null))
for(const [w,definition] of words) { d[hash(w)][w]=definition; const k=[...w].sort().join(''); (a[hash(k)][k]??=[]).push(w) }
for(let i=0;i<256;i++) { write('__data/word/'+i+'.json',JSON.stringify(d[i])); write('__data/anagram/'+i+'.json',JSON.stringify(a[i])) }
const ranked=getRankedPatternRoutes(160000)
const patterns=new Map(ranked.map(r=>[r.slug,{count:r.matchCount,words:[] as string[]}]))
function add(slug:string,w:string) { const found=patterns.get(slug); if(found && found.words.length < 80 && found.words[found.words.length-1]!==w) found.words.push(w) }
for(const w of [...words.keys()].sort()) {
  const n=w.length; if(n<2||n>15) continue
  for(let i=1;i<=Math.min(7,n-1);i++) { add(n+'-letter-words-starting-with-'+w.slice(0,i),w); add(n+'-letter-words-ending-in-'+w.slice(-i),w) }
  for(let i=2;i<=Math.min(6,n-1);i++) for(let j=0;j<=n-i;j++) add(n+'-letter-words-containing-'+w.slice(j,j+i),w)
}
const p=Array.from({length:256},()=>Object.create(null))
for(const [k,v] of patterns) p[hash(k)][k]=v
for(let i=0;i<256;i++) write('__data/pattern/'+i+'.json',JSON.stringify(p[i]))
const site='https://unscramblehq.com', total=Math.ceil(ranked.length/5000)
for(let i=0;i<total;i++) {
 const xml='<?xml version="1.0" encoding="UTF-8"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">'+ranked.slice(i*5000,(i+1)*5000).map(r=>'<url><loc>'+site+'/pattern/'+r.slug+'</loc></url>').join('')+'</urlset>'
 for(const f of ['pattern-sitemaps','sitemaps']) write(f+'/'+(i+1)+'.xml',xml)
}
const index='<?xml version="1.0" encoding="UTF-8"?><sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">'+Array.from({length:total},(_,i)=>'<sitemap><loc>'+site+'/pattern-sitemaps/'+(i+1)+'</loc></sitemap>').join('')+'</sitemapindex>'
write('pattern-sitemap.xml',index)
console.log('Static dictionary:',words.size,'words;',ranked.length,'pattern routes;',total,'sitemap files')
EOF
npx --no-install esbuild scripts/.cf-generate.ts --bundle --platform=node --format=esm --outfile=.cf-generator.mjs
node .cf-generator.mjs
cat > .cf-worker.mjs <<'EOF'
const site='https://unscramblehq.com';
function hash(s) { let h=2166136261; for(const c of s) h=Math.imul(h^c.charCodeAt(0),16777619); return (h>>>0)%256 }
const esc=s=>String(s).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
function asset(env,req,path) { return env.ASSETS.fetch(new Request(new URL(path,req.url),{method:req.method==='HEAD'?'GET':req.method})); }
async function bucket(env,req,kind,key) { const r=await asset(env,req,'/__data/'+kind+'/'+hash(key)+'.json'); if(!r.ok) return {}; return r.json(); }
const scores={a:1,e:1,i:1,o:1,u:1,l:1,n:1,s:1,t:1,r:1,d:2,g:2,b:3,c:3,m:3,p:3,f:4,h:4,v:4,w:4,y:4,k:5,j:8,x:8,q:10,z:10};
const score=w=>[...w].reduce((total,c)=>total+(scores[c]||0),0);
const wordlink=w=>'<a class="tile" href="/word/'+esc(w)+'">'+esc(w.toUpperCase())+' <small>'+score(w)+'</small></a>';
const layout=(title,description,path,body)=>'<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>'+esc(title)+' | UnscrambleHQ</title><meta name="description" content="'+esc(description)+'"><link rel="canonical" href="'+site+esc(path)+'"><style>body{margin:0;font:16px system-ui;color:#17223b;background:#f4f7fb}header,footer{background:white;padding:18px 5%;border-bottom:1px solid #e0e5ee}header a,footer a{color:#155cc3;margin-right:18px;text-decoration:none;font-weight:700}main{max-width:1050px;margin:auto;padding:36px 20px}section{background:white;border:1px solid #e0e5ee;border-radius:18px;padding:24px;margin:20px 0}h1{font-size:clamp(30px,6vw,48px);margin:0 0 10px}h2{font-size:24px}a{color:#155cc3}form{display:flex;flex-wrap:wrap;gap:10px}input,button{font:inherit;padding:13px;border:1px solid #ccd5e2;border-radius:10px}button{background:#155cc3;color:white;border:none;font-weight:700}input{flex:1;min-width:160px}.tiles{display:flex;flex-wrap:wrap;gap:9px}.tile{background:#eef3fb;padding:10px 14px;border-radius:9px;text-decoration:none;font-weight:700}.tile small{color:#54657a;margin-left:7px}.muted{color:#586780}footer{margin-top:30px}</style></head><body><header><a href="/">UnscrambleHQ</a><a href="/word-finder">Word Finder</a><a href="/anagram-solver">Anagram Solver</a><a href="/wordle-helper">Wordle Helper</a></header><main>'+body+'</main><footer><a href="/">Home</a><a href="/privacy-policy">Privacy Policy</a><a href="/terms">Terms</a><a href="/contact">Contact</a><a href="/sitemap.xml">Sitemap</a></footer></body></html>';
const html=(title,desc,path,body,status=200)=>new Response(layout(title,desc,path,body),{status,headers:{'Content-Type':'text/html; charset=utf-8','Cache-Control':status===200?'public, max-age=600':'no-store'}});
export default {async fetch(req,env){
 const url=new URL(req.url),path=url.pathname.replace(/\/$/,'')||'/';
 if(!['GET','HEAD'].includes(req.method)) return new Response('Method not allowed',{status:405});
 if(path==='/api/health') return Response.json({status:'ok',hosting:'cloudflare'});
 if(/^\/(pattern-sitemaps|sitemaps)\/\d+$/.test(path)) { const r=await asset(env,req,path+'.xml'); if(r.ok) return new Response(r.body,{headers:{'Content-Type':'application/xml; charset=utf-8','Cache-Control':'public, max-age=86400'}}); return new Response('Sitemap not found',{status:404}); }
 if(/^\/word\/[a-z]{1,45}$/i.test(path)) {
   const w=path.split('/')[2].toLowerCase(); const data=await bucket(env,req,'word',w); if(!Object.hasOwn(data,w)) return html('Word not found','Word not found',path,'<h1>Word not found</h1><p><a href="/word-finder">Find words from your letters</a></p>',404);
   const key=[...w].sort().join(''); const ana=(await bucket(env,req,'anagram',key))[key]||[]; const vowels=[...w].filter(c=>'aeiou'.includes(c)).length;
   const title=w.toUpperCase()+' Meaning, Scrabble Score & Word Details'; const description='Definition and word-game details for '+w+', including Scrabble score and anagrams.';
   return html(title,description,path,'<a href="/">Home</a><section><h1>'+esc(w.toUpperCase())+'</h1><p>'+esc(data[w]||'Dictionary word')+'</p><p><strong>'+w.length+'</strong> letters · <strong>'+score(w)+'</strong> Scrabble points · '+vowels+' vowels · '+(w.length-vowels)+' consonants</p><div class="tiles">'+[...w].map(c=>'<span class="tile">'+c.toUpperCase()+' <small>'+score(c)+'</small></span>').join('')+'</div></section><section><h2>Anagrams of '+esc(w.toUpperCase())+'</h2><div class="tiles">'+ana.filter(x=>x!==w).map(wordlink).join('')+'</div><p><a href="/word-finder?letters='+w+'">Find more words from these letters</a></p></section><section><h2>Explore related word lists</h2><p><a href="/'+w.length+'-letter-words">'+w.length+' letter words</a> · <a href="/words-starting-with-'+w.slice(0,2)+'">Starts with '+w.slice(0,2).toUpperCase()+'</a> · <a href="/words-ending-in-'+w.slice(-2)+'">Ends in '+w.slice(-2).toUpperCase()+'</a></p></section>');
 }
 if(/^\/pattern\/[a-z0-9-]{4,80}$/.test(path)) {
   const slug=path.split('/')[2], data=(await bucket(env,req,'pattern',slug))[slug]; if(!data) return html('Pattern not found','Pattern not found',path,'<h1>Pattern not found</h1><p><a href="/word-finder">Find words</a></p>',404);
   const title=slug.replace(/-/g,' ').replace(/^\d+/,m=>m).replace(/\b\w/g,c=>c.toUpperCase());
   return html(title,'Explore '+data.count+' matching words and their Scrabble scores.',path,'<section><h1>'+esc(title)+'</h1><p>'+data.count+' matching words. '+(data.count>data.words.length?'Showing '+data.words.length+' alphabetically.':'')+'</p><div class="tiles">'+data.words.map(wordlink).join('')+'</div></section><p><a href="/word-finder">Filter more words</a></p>');
 }
 if(path.includes('..')||path.includes(String.fromCharCode(92))) return new Response('Not found',{status:404});
 const stem=path==='/'?'/index':path;
 if(req.headers.get('RSC')==='1') { const r=await asset(env,req,stem+'.rsc'); if(r.ok) return new Response(r.body,{headers:{'Content-Type':'text/x-component','Vary':'RSC'}}); }
 let r=await asset(env,req,stem+'.html'); if(r.ok) return new Response(r.body,{headers:{'Content-Type':'text/html; charset=utf-8','Cache-Control':'public, max-age=300'}});
 r=await asset(env,req,path); if(r.ok) return r;
 return html('Page not found','Page not found',path,'<h1>Page not found</h1><p><a href="/">Return home</a></p>',404);
}};
EOF
cat > wrangler.jsonc <<'EOF'
{
 "$schema":"node_modules/wrangler/config-schema.json",
 "name":"unscramblehq",
 "main":".cf-worker.mjs",
 "compatibility_date":"2026-12-17",
 "assets":{"directory":".cf-assets","binding":"ASSETS","html_handling":"none"},
 "observability":{"enabled":false}
}
EOF
node --check .cf-worker.mjs
test -f .cf-assets/index.html
find .cf-assets -type f | wc -l
