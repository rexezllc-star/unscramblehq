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
const searchable=Array.from({length:46},()=>[] as [string,string][])
for(const [w,definition] of words) if(w.length>=2&&w.length<=45) searchable[w.length].push([w,definition])
for(let i=2;i<=45;i++) write('__data/search/'+i+'.json',JSON.stringify(searchable[i]))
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
const wordUrls=[...words.keys()].filter(w=>w.length<=45).sort().map(w=>site+'/word/'+w)
const wordTotal=Math.ceil(wordUrls.length/5000)
const xmlSet=(urls:string[])=>'<?xml version="1.0" encoding="UTF-8"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">'+urls.map(u=>'<url><loc>'+u+'</loc></url>').join('')+'</urlset>'
for(let i=0;i<wordTotal;i++) write('word-sitemaps/'+(i+1)+'.xml',xmlSet(wordUrls.slice(i*5000,(i+1)*5000)))
const staticUrls=new Set<string>([site+'/',...['word-finder','anagram-solver','scrabble-word-finder','wordle-helper','about','contact','privacy-policy','terms','disclaimer'].map(p=>site+'/'+p)])
for(const e of readdirSync(out,{withFileTypes:true})) if(e.isFile()&&/^(?:[2-9]|1[0-5])-letter-words\.html$|^words-(?:starting-with|ending-in|containing)-[a-z]+\.html$/.test(e.name))staticUrls.add(site+'/'+e.name.slice(0,-5))
write('core-sitemap.xml',xmlSet([...staticUrls]))
const sitemapRefs=[site+'/core-sitemap.xml',...Array.from({length:wordTotal},(_,i)=>site+'/word-sitemaps/'+(i+1)),...Array.from({length:total},(_,i)=>site+'/pattern-sitemaps/'+(i+1))]
write('sitemap.xml','<?xml version="1.0" encoding="UTF-8"?><sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">'+sitemapRefs.map(u=>'<sitemap><loc>'+u+'</loc></sitemap>').join('')+'</sitemapindex>')
console.log('SEO inventory:',wordUrls.length,'dictionary URLs,',ranked.length,'pattern URLs,',staticUrls.size,'core URLs')
console.log('Static dictionary:',words.size,'words;',ranked.length,'pattern routes;',total,'sitemap files')
EOF
npx --no-install esbuild scripts/.cf-generate.ts --bundle --platform=node --format=esm --outfile=.cf-generator.mjs
node .cf-generator.mjs
cat > .cf-assets/word-intelligence-v2.js <<'CLIENT'
(()=>{
'use strict';
const $=id=>document.getElementById(id), esc=s=>String(s??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const S={a:1,e:1,i:1,o:1,u:1,l:1,n:1,s:1,t:1,r:1,d:2,g:2,b:3,c:3,m:3,p:3,f:4,h:4,v:4,w:4,y:4,k:5,j:8,x:8,q:10,z:10}, W={a:1,b:4,c:4,d:2,e:1,f:4,g:3,h:3,i:1,j:10,k:5,l:2,m:4,n:2,o:1,p:4,q:10,r:1,s:1,t:1,u:2,v:5,w:4,x:8,y:3,z:10};
const sum=(w,s=S)=>[...w].reduce((n,c)=>n+(s[c]||0),0), key=w=>[...w].sort().join(''), clean=w=>w.toLowerCase().replace(/[^a-z?]/g,''), plain=w=>clean(w).replace(/\?/g,''), count=w=>[...w].reduce((a,c)=>(a[c]=(a[c]||0)+1,a),{}), cache=new Map();
const load=async n=>{if(n<2||n>45)return [];if(!cache.has(n))cache.set(n,fetch('/__data/search/'+n+'.json').then(r=>{if(!r.ok)throw Error('Dictionary data could not load');return r.json()}));return cache.get(n)};
const range=(a,b)=>Array.from({length:Math.max(0,b-a+1)},(_,i)=>i+a), get=async(a,b)=>(await Promise.all(range(a,b).map(load))).flat();
function fit(w,rack){const c={...rack};let blanks=c['?']||0,points=0;for(const l of w){if(c[l]>0){c[l]--;points+=S[l]}else if(blanks>0)blanks--;else return null}return points}
const tile=(w,score=sum(w))=>'<a class="tile" href="/word/'+esc(w)+'">'+esc(w.toUpperCase())+' <small>'+score+'</small></a>', tiles=arr=>arr.length?'<div class="tiles">'+arr.map(x=>tile(Array.isArray(x)?x[0]:x)).join('')+'</div>':'<p class="muted">No matching words in the current dictionary.</p>', section=(title,body)=>'<section><h2>'+esc(title)+'</h2>'+body+'</section>', metric=(n,t)=>'<div class="metric"><strong>'+esc(n)+'</strong><span>'+esc(t)+'</span></div>', card=r=>'<article class="result"><a class="wordname" href="/word/'+esc(r.w)+'">'+esc(r.w.toUpperCase())+'</a><span class="points">'+r.score+' pts</span><p>'+esc(r.d||'Listed in the dictionary; definition not available.')+'</p><div class="muted">'+r.w.length+' letters · WWF '+sum(r.w,W)+' · '+([...r.w].filter(c=>'aeiou'.includes(c)).length)+' vowels</div><div class="actions"><a href="/word/'+esc(r.w)+'">Word intelligence →</a><button type="button" data-copy="'+esc(r.w)+'">Copy</button></div></article>';
function wireCopy(){document.addEventListener('click',async e=>{const b=e.target.closest('[data-copy]');if(b){try{await navigator.clipboard.writeText(b.dataset.copy);b.textContent='Copied'}catch{b.textContent='Copy unavailable'}}})}wireCopy();
async function finder(){const form=$('searchform'),out=$('searchresults');if(!form||!out)return;const mode=form.dataset.mode,params=new URLSearchParams(location.search);for(const el of form.elements){if(el.name&&params.has(el.name))el.value=params.get(el.name)}let job=0;
async function run(){const token=++job,v=Object.fromEntries(new FormData(form)),letters=clean(v.letters||''),exact=Number(v.exact)||0,lo=exact||Math.max(2,Number(v.min)||2),hi=exact||Math.min(45,Number(v.max)||(mode==='wordle'?5:letters.length)),starts=plain(v.starts||''),ends=plain(v.ends||''),contains=plain(v.contains||''),ex=plain(v.exclude||''),pattern=(v.pattern||'').toLowerCase().replace(/[^a-z?]/g,'');if(mode!=='wordle'&&!letters){out.innerHTML=section('Enter your letters','<p>Try LISTEN, REACT, or use ? for a blank tile.</p>');return}if(hi<lo||lo>45||hi>45){out.innerHTML=section('Check the length filters','<p>Minimum length must not exceed maximum length.</p>');return}out.innerHTML=section('Searching the dictionary…','<p>Finding valid words and calculating scores.</p>');try{const data=await get(lo,hi);if(token!==job)return;const rack=count(letters),required=count(contains),rows=[];for(const [w,d] of data){if(starts&&!w.startsWith(starts)||ends&&!w.endsWith(ends)||ex&&[...ex].some(c=>w.includes(c)))continue;if(mode==='wordle'){if(w.length!==5||pattern&&([...pattern].some((c,i)=>c!=='?'&&w[i]!==c)))continue;const f=count(w);if(Object.keys(required).some(c=>(f[c]||0)<required[c]))continue}else if(contains&&!w.includes(contains))continue;const score=mode==='wordle'?sum(w):fit(w,rack);if(score===null||mode==='anagram'&&w.length!==letters.length||score<(Number(v.score)||0))continue;rows.push({w,d,score})}rows.sort((a,b)=>v.sort==='alpha'?a.w.localeCompare(b.w):v.sort==='score'?b.score-a.score||b.w.length-a.w.length||a.w.localeCompare(b.w):b.w.length-a.w.length||b.score-a.score||a.w.localeCompare(b.w));const best=[...rows].sort((a,b)=>b.score-a.score||b.w.length-a.w.length||a.w.localeCompare(b.w)).slice(0,6),ans=rows.filter(r=>r.w.length===letters.length),exactWord=rows.find(r=>r.w===letters);let html='<section><h2>'+rows.length.toLocaleString()+' words found'+(letters?' for '+esc(letters.toUpperCase()):'')+'</h2><div class="metrics">'+metric(rows.length,'Matches')+metric(best[0]?.score||0,'Highest rack score')+metric(rows.reduce((m,r)=>Math.max(m,r.w.length),0),'Longest word')+metric(mode==='wordle'?5:ans.length,mode==='wordle'?'Answer length':'Full-length matches')+'</div></section>';if(exactWord)html+=section('Dictionary match',card(exactWord));if(best.length)html+=section('Best plays','<div class="resultgrid">'+best.map(card).join('')+'</div>');if(ans.length&&mode!=='wordle')html+=section('Full-length anagrams',tiles(ans.map(x=>x.w)));if(!rows.length)html+=section('No results','<p>Try fewer filters, a different letter combination, or a blank tile.</p>');const groups=new Map();for(const r of rows){if(!groups.has(r.w.length))groups.set(r.w.length,[]);groups.get(r.w.length).push(r)}let groupHtml='';for(const [len,items] of [...groups].sort((a,b)=>b[0]-a[0]))groupHtml+='<section><h2>'+len+'-letter words <small>('+items.length+')</small></h2><div class="resultgrid">'+items.slice(0,24).map(card).join('')+'</div>'+(items.length>24?'<button class="more" data-length="'+len+'">Show all '+items.length+' words</button>':'')+'</section>';out.innerHTML=html+groupHtml;out.querySelectorAll('.more').forEach(b=>b.addEventListener('click',()=>{const items=groups.get(Number(b.dataset.length));b.previousElementSibling.insertAdjacentHTML('beforeend',items.slice(24).map(card).join(''));b.remove()}));}catch(e){if(token===job)out.innerHTML=section('Search unavailable','<p>We could not load dictionary data. Please retry.</p>')}}
form.addEventListener('submit',e=>{e.preventDefault();const p=new URLSearchParams(new FormData(form));history.replaceState(null,'',location.pathname+'?'+p);run()});form.addEventListener('reset',()=>{setTimeout(()=>{history.replaceState(null,'',location.pathname);run()},0)});if(params.size||mode==='wordle')run();}
async function detail(){const out=$('wordintelligence');if(!out)return;const w=out.dataset.word,n=w.length;try{const data=await get(2,Math.min(45,n+1)),rack=count(w),same=[],sub=[],prefix=[],suffix=[],pattern=[],score=[],extended=[];for(const [v] of data){if(v===w)continue;if(v.length<=n&&fit(v,rack)!==null)sub.push(v);if(v.length===n){if(key(v)===key(w))same.push(v);if(v.startsWith(w.slice(0,2)))prefix.push(v);if(v.endsWith(w.slice(-2)))suffix.push(v);if([...v].filter((c,i)=>c!==w[i]).length===1)pattern.push(v);if(sum(v)===sum(w))score.push(v)}if(v.length===n+1&&(v.startsWith(w)||v.endsWith(w)))extended.push(v)}sub.sort((a,b)=>b.length-a.length||sum(b)-sum(a)||a.localeCompare(b));const show=(title,list,desc)=>section(title,'<p class="muted">'+esc(desc)+'</p>'+tiles(list.slice(0,36))+(list.length>36?'<p class="muted">Showing 36 of '+list.length+' matches.</p>':''));out.innerHTML=show('Words made from '+w.toUpperCase(),sub,'Smaller playable words and full-length rearrangements from the same letters.')+show('Word extensions',extended,'Words formed by adding one letter at the beginning or end.')+show('Similar letter patterns',pattern,'Same length with exactly one different letter.')+show('Same prefix',prefix,'Words beginning with '+w.slice(0,2).toUpperCase())+show('Same ending',suffix,'Words ending with '+w.slice(-2).toUpperCase())+show('Comparable Scrabble scores',score,'Same word length and base tile score.')+section('Crossword intelligence','<p>Pattern: <strong>'+esc(w[0].toUpperCase()+' '.concat(Array(Math.max(0,n-2)).fill('□').join(' '))+(n>1?' '+w.at(-1).toUpperCase():''))+'</strong></p><p>Look for '+n+'-letter answers beginning with '+esc(w[0].toUpperCase())+' and ending in '+esc(w.at(-1).toUpperCase())+'.</p><a href="/word-finder?letters='+esc(w)+'">Explore all words from these letters</a>')}catch{out.innerHTML=section('Related word data unavailable','<p>Try again shortly.</p>')}}
finder();detail();
})();
CLIENT
node --check .cf-assets/word-intelligence-v2.js
# Use a real navigation from the homepage, including when Next hydration is unavailable.
node - <<'HOME'
const fs=require('node:fs');const f='.cf-assets/index.html';let h=fs.readFileSync(f,'utf8');const js='<script>document.addEventListener("submit",function(e){const f=e.target;const i=f.querySelector("input");if(i&&i.value.trim()){e.preventDefault();e.stopImmediatePropagation();location.assign("/word-finder?letters="+encodeURIComponent(i.value.trim()))}},true);</script>';fs.writeFileSync(f,h.replace('</body>',js+'</body>'));
HOME
cat > .cf-worker.mjs <<'EOF'
const site='https://unscramblehq.com';
function hash(s) { let h=2166136261; for(const c of s) h=Math.imul(h^c.charCodeAt(0),16777619); return (h>>>0)%256 }
const esc=s=>String(s).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
function asset(env,req,path) { return env.ASSETS.fetch(new Request(new URL(path,req.url),{method:req.method==='HEAD'?'GET':req.method})); }
async function bucket(env,req,kind,key) { const r=await asset(env,req,'/__data/'+kind+'/'+hash(key)+'.json'); if(!r.ok) return {}; return r.json(); }
const scores={a:1,e:1,i:1,o:1,u:1,l:1,n:1,s:1,t:1,r:1,d:2,g:2,b:3,c:3,m:3,p:3,f:4,h:4,v:4,w:4,y:4,k:5,j:8,x:8,q:10,z:10};
const score=w=>[...w].reduce((total,c)=>total+(scores[c]||0),0);
const wordlink=w=>'<a class="tile" href="/word/'+esc(w)+'">'+esc(w.toUpperCase())+' <small>'+score(w)+'</small></a>';
const layout=(title,description,path,body)=>'<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>'+esc(title)+' | UnscrambleHQ</title><meta name="description" content="'+esc(description)+'"><link rel="canonical" href="'+site+esc(path)+'"><style>body{margin:0;font:16px system-ui;color:#17223b;background:#f4f7fb}header,footer{background:white;padding:18px 5%;border-bottom:1px solid #e0e5ee}header a,footer a{color:#155cc3;margin-right:18px;text-decoration:none;font-weight:700}main{max-width:1050px;margin:auto;padding:36px 20px}section{background:white;border:1px solid #e0e5ee;border-radius:18px;padding:24px;margin:20px 0}h1{font-size:clamp(30px,6vw,48px);margin:0 0 10px}h2{font-size:24px}a{color:#155cc3}form{display:flex;flex-wrap:wrap;gap:10px}input,button{font:inherit;padding:13px;border:1px solid #ccd5e2;border-radius:10px}button{background:#155cc3;color:white;border:none;font-weight:700}input{flex:1;min-width:160px}.tiles{display:flex;flex-wrap:wrap;gap:9px}.tile{background:#eef3fb;padding:10px 14px;border-radius:9px;text-decoration:none;font-weight:700}.tile small{color:#54657a;margin-left:7px}.muted{color:#586780}footer{margin-top:30px}.metrics,.resultgrid{display:grid;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));gap:14px}.metric,.result{border:1px solid #dce4ee;background:#f9fbfe;border-radius:14px;padding:17px}.metric strong{font-size:29px;display:block;color:#155cc3}.metric span{font-size:13px;color:#586780}.result{position:relative}.wordname{font-size:22px;font-weight:800;text-decoration:none}.points{float:right;background:#dfebfc;color:#174d96;font-weight:700;padding:5px 8px;border-radius:7px}.result p{min-height:2em}.actions{display:flex;align-items:center;justify-content:space-between;margin-top:12px;gap:8px}.actions button,.more{padding:8px 12px;font-size:13px}.more{margin-top:16px}.fields{display:grid;grid-template-columns:repeat(auto-fit,minmax(140px,1fr));gap:12px;width:100%;margin:12px 0}.fields label{display:flex;flex-direction:column;gap:5px;font-size:14px;font-weight:600}.fields input,.fields select{min-width:0;width:100%;box-sizing:border-box;background:white}.searchrow{display:flex;gap:10px;width:100%;flex-wrap:wrap}.searchrow input{min-width:160px;flex:1}.resultgrid small{font-weight:400} h2 small{font-size:15px;color:#586780}.hero{background:#173863;color:white;border:none}.hero p{color:#d6e5fa}.hero h1{font-size:clamp(28px,5vw,45px)}@media(max-width:600px){main{padding:15px 12px}section{padding:16px}header a,footer a{display:inline-block;margin:5px 9px}.metrics{grid-template-columns:repeat(2,minmax(0,1fr))}.resultgrid{grid-template-columns:1fr}.fields{grid-template-columns:repeat(2,minmax(0,1fr))}.searchrow button{width:100%}}</style></head><body><header><a href="/">UnscrambleHQ</a><a href="/word-finder">Word Finder</a><a href="/anagram-solver">Anagram Solver</a><a href="/wordle-helper">Wordle Helper</a></header><main>'+body+'</main><footer><a href="/">Home</a><a href="/privacy-policy">Privacy Policy</a><a href="/terms">Terms</a><a href="/contact">Contact</a><a href="/sitemap.xml">Sitemap</a></footer></body></html>';
const html=(title,desc,path,body,status=200)=>new Response(layout(title,desc,path,body),{status,headers:{'Content-Type':'text/html; charset=utf-8','Cache-Control':status===200?'public, max-age=600':'no-store'}});
const scriptTag='<script src="/word-intelligence-v2.js" defer></script>';
function searchPage(path) {const mode=path==='/wordle-helper'?'wordle':path==='/anagram-solver'?'anagram':'finder'; const title=mode==='wordle'?'Wordle Helper':mode==='anagram'?'Anagram Solver':path==='/scrabble-word-finder'?'Scrabble Word Finder':'Word Finder & Unscrambler'; const fields=mode==='wordle'?'<label>Known positions (? for unknown)<input name="pattern" maxlength="5" placeholder="?r??e" pattern="[A-Za-z?]{0,5}"></label><label>Included letters<input name="contains" placeholder="e,r"></label><label>Excluded letters<input name="exclude" placeholder="stn"></label>':'<label>Minimum length<input name="min" type="number" min="2" max="45" placeholder="2"></label><label>Maximum length<input name="max" type="number" min="2" max="45"></label><label>Exact length<input name="exact" type="number" min="2" max="45"></label><label>Starts with<input name="starts" placeholder="st"></label><label>Ends with<input name="ends" placeholder="ing"></label><label>Contains<input name="contains" placeholder="at"></label><label>Exclude letters<input name="exclude"></label>';return html(title,'Find valid words, anagrams, scores and dictionary information with advanced filters.',path,'<section class="hero"><h1>'+title+'</h1><p>Explore word possibilities, compare scores and discover detailed word intelligence.</p></section><section><form id="searchform" data-mode="'+mode+'"><div class="searchrow">'+(mode==='wordle'?'':'<input name="letters" aria-label="Enter letters" placeholder="Enter letters (e.g. LISTEN)" maxlength="45" autocomplete="off" required>')+'<button type="submit">'+(mode==='wordle'?'Find possible answers':'Find Words')+'</button><button type="reset" style="background:#52647d">Clear</button></div><div class="fields">'+fields+'<label>Minimum score<input name="score" type="number" min="0" placeholder="0"></label><label>Sort results<select name="sort"><option value="longest">Longest first</option><option value="score">Highest score</option><option value="alpha">Alphabetical</option></select></label></div></form><p class="muted">'+(mode==='wordle'?'Enter known positions, included letters and excluded letters. Results are dictionary candidates, not guaranteed puzzle answers.':'Use ? for a blank tile. Blank tiles score zero in rack results. Results use our dictionary; official competition lists may differ.')+'</p></section><div id="searchresults" aria-live="polite"><section><h2>Enter your letters</h2><p>Try LISTEN, REACT, or TCA to explore the dictionary.</p></section></div>'+scriptTag);}
export default {async fetch(req,env){
 const url=new URL(req.url),path=url.pathname.replace(/\/$/,'')||'/';
 if(!['GET','HEAD'].includes(req.method)) return new Response('Method not allowed',{status:405});
 if(path==='/'&&url.searchParams.get('letters')) return Response.redirect(site+'/word-finder?letters='+encodeURIComponent(url.searchParams.get('letters')),302);
 if(['/word-finder','/anagram-solver','/scrabble-word-finder','/wordle-helper'].includes(path)) return searchPage(path);
 if(path==='/api/health') return Response.json({status:'ok',hosting:'cloudflare'});
 if(/^\/(pattern-sitemaps|word-sitemaps|sitemaps)\/\d+$/.test(path)) { const r=await asset(env,req,path+'.xml'); if(r.ok) return new Response(r.body,{headers:{'Content-Type':'application/xml; charset=utf-8','Cache-Control':'public, max-age=86400'}}); return new Response('Sitemap not found',{status:404}); }
 if(/^\/word\/[a-z]{1,45}$/i.test(path)) {
   const w=path.split('/')[2].toLowerCase(); const data=await bucket(env,req,'word',w); if(!Object.hasOwn(data,w)) return html('Word not found','Word not found',path,'<h1>Word not found</h1><p><a href="/word-finder">Find words from your letters</a></p>',404);
   const key=[...w].sort().join(''); const ana=(await bucket(env,req,'anagram',key))[key]||[]; const vowels=[...w].filter(c=>'aeiou'.includes(c)).length;
   const title=w.toUpperCase()+' Meaning, Scrabble Score & Word Details'; const description='Definition and word-game details for '+w+', including Scrabble score and anagrams.';
   return html(title,description,path,'<a href="/">Home</a><section><h1>'+esc(w.toUpperCase())+'</h1><p>'+esc(data[w]||'Dictionary word')+'</p><p><strong>'+w.length+'</strong> letters · <strong>'+score(w)+'</strong> Scrabble points · '+vowels+' vowels · '+(w.length-vowels)+' consonants</p><div class="metrics">'+[['Distinct letters',new Set(w).size],['Vowels',vowels],['Consonants',w.length-vowels],['Repeated letters',w.length-new Set(w).size]].map(([label,value])=>'<div class="metric"><strong>'+value+'</strong><span>'+label+'</span></div>').join('')+'</div><p>Base score excludes board bonuses and blank tiles.</p><div class="tiles">'+[...w].map(c=>'<span class="tile">'+c.toUpperCase()+' <small>'+score(c)+'</small></span>').join('')+'</div></section><section><h2>Anagrams of '+esc(w.toUpperCase())+'</h2><div class="tiles">'+ana.filter(x=>x!==w).map(wordlink).join('')+'</div><p><a href="/word-finder?letters='+w+'">Find more words from these letters</a></p></section><section><h2>Explore related word lists</h2><p><a href="/'+w.length+'-letter-words">'+w.length+' letter words</a> · <a href="/words-starting-with-'+w.slice(0,2)+'">Starts with '+w.slice(0,2).toUpperCase()+'</a> · <a href="/words-ending-in-'+w.slice(-2)+'">Ends in '+w.slice(-2).toUpperCase()+'</a></p></section><div id="wordintelligence" data-word="'+esc(w)+'"><section><h2>Related word intelligence</h2><p>Loading related dictionary words…</p></section></div>'+scriptTag);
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
