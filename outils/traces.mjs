// Récupère le tracé routier réel de chaque axe (données OpenStreetMap, via le serveur de démonstration OSRM),
// le simplifie et écrit traces.js. Usage : node traces.mjs <dossier de sortie>
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';

const AXES = {
  n3:  [[3.866,11.517],[3.783,11.383],[3.883,10.850],[3.800,10.133],[4.050,9.700]],
  n4:  [[3.866,11.517],[4.167,11.533],[4.750,11.230],[4.883,10.800],[5.150,10.517],[5.478,10.418]],
  n5:  [[4.050,9.700],[4.950,9.933],[5.150,10.183],[5.478,10.418]],
  n10: [[3.866,11.517],[3.900,12.520],[3.983,13.183],[4.578,13.685]],
  n1s: [[4.578,13.685],[5.883,14.550],[6.517,14.300],[7.317,13.583]],
  n1n: [[7.317,13.583],[9.300,13.400],[9.760,13.960],[10.590,14.320]],
};
const TOL = 120; // mètres

const RAD = Math.PI / 180;
const dist = (a, b) => { const dl = (b[0]-a[0])*RAD, dn = (b[1]-a[1])*RAD; const h = Math.sin(dl/2)**2 + Math.cos(a[0]*RAD)*Math.cos(b[0]*RAD)*Math.sin(dn/2)**2; return 12742000*Math.asin(Math.sqrt(h)); };
function ecartSeg(p, a, b){
  const kx = Math.cos(a[0]*RAD)*111320, ky = 110540;
  const bx = (b[1]-a[1])*kx, by = (b[0]-a[0])*ky, px = (p[1]-a[1])*kx, py = (p[0]-a[0])*ky;
  const k = Math.max(0, Math.min(1, (px*bx+py*by)/(bx*bx+by*by||1)));
  return Math.hypot(px-k*bx, py-k*by);
}
function simplifier(pts, tol){            // Douglas-Peucker itératif
  const garde = new Uint8Array(pts.length); garde[0] = garde[pts.length-1] = 1;
  const pile = [[0, pts.length-1]];
  while (pile.length){
    const [i, j] = pile.pop(); let m = -1, dm = tol;
    for (let k = i+1; k < j; k++){ const d = ecartSeg(pts[k], pts[i], pts[j]); if (d > dm){ dm = d; m = k; } }
    if (m > 0){ garde[m] = 1; pile.push([i, m], [m, j]); }
  }
  return pts.filter((_, k) => garde[k]);
}

const out = {};
for (const [id, vias] of Object.entries(AXES)){
  const url = 'https://router.project-osrm.org/route/v1/driving/' + vias.map(v => v[1] + ',' + v[0]).join(';') + '?overview=full&geometries=geojson';
  const r = await fetch(url, { headers: { 'User-Agent': 'route-proto/0.1' } });
  if (!r.ok) throw new Error(id + ' HTTP ' + r.status);
  const j = await r.json();
  if (j.code !== 'Ok') throw new Error(id + ' ' + j.code);
  const brut = j.routes[0].geometry.coordinates.map(c => [c[1], c[0]]);
  const s = simplifier(brut, TOL).map(p => [+p[0].toFixed(4), +p[1].toFixed(4)]);
  let L = 0; for (let i = 1; i < s.length; i++) L += dist(s[i-1], s[i]);
  console.log(id, 'OSRM', (j.routes[0].distance/1000).toFixed(0), 'km | simplifié', (L/1000).toFixed(0), 'km |', brut.length, '->', s.length, 'points | écarts des étapes (m):', j.waypoints.map(w => Math.round(w.distance)).join(','));
  out[id] = s;
  await new Promise(x => setTimeout(x, 1200));
}
const js = '/* Tracés réels des routes nationales, simplifiés à ' + TOL + ' m près.\n   Source : © contributeurs OpenStreetMap (licence ODbL), itinéraires calculés avec OSRM. Fichier généré : ne pas modifier à la main. */\n'
  + 'const TRACES = {\n' + Object.entries(out).map(([id, s]) => '  ' + id + ':' + JSON.stringify(s)).join(',\n') + '\n};\n';
writeFileSync(join(process.argv[2], 'traces.js'), js);
console.log('traces.js', (js.length/1024).toFixed(0), 'Ko');
