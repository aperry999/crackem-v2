/**
 * Place lookup for "Add a brewery", from OpenStreetMap (Nominatim). OSM data may be stored
 * and shown with credit ("© OpenStreetMap contributors"), unlike Google's. Low volume only:
 * one search when the person taps Search, never as-you-type (Nominatim usage policy).
 */
export type OsmPlace = { osm: string; name: string; address: string | null; town: string | null; lat: number; lon: number; website: string | null };

const BASE = 'https://nominatim.openstreetmap.org';
const HEADERS = { 'User-Agent': 'Crackem/3.0 (https://crackem.beer)', Referer: 'https://crackem.beer' };

type Raw = {
  osm_type: string; osm_id: number; lat: string; lon: string; name?: string; display_name: string;
  address?: Record<string, string>; extratags?: Record<string, string>;
};

function town(a: Record<string, string> = {}) {
  return a.city || a.town || a.village || a.municipality || a.suburb || a.hamlet || null;
}

function toPlace(r: Raw): OsmPlace {
  const a = r.address ?? {};
  // US style "12 Main St"; most other countries write the number after the street ("Calle Granada 12").
  const street = (!a.country_code || a.country_code === 'us' ? [a.house_number, a.road] : [a.road, a.house_number]).filter(Boolean).join(' ');
  const t = town(a);
  const us = !a.country_code || a.country_code === 'us';
  return {
    osm: `${r.osm_type}/${r.osm_id}`,
    name: r.name || r.display_name.split(',')[0],
    address: [street, t, us ? a.state : null].filter(Boolean).join(', ') || null,  // abroad the region (Andalucía) is noise
    town: t,
    lat: Number(r.lat),
    lon: Number(r.lon),
    website: r.extratags?.website || r.extratags?.['contact:website'] || null,
  };
}

/** Places matching the name within about 30 miles of the person. */
export async function searchPlaces(q: string, near: { lat: number; lon: number }): Promise<OsmPlace[]> {
  const d = 0.45;
  const qs = new URLSearchParams({
    q, format: 'jsonv2', addressdetails: '1', extratags: '1', limit: '6', bounded: '1',
    viewbox: [near.lon - d, near.lat + d, near.lon + d, near.lat - d].join(','),
  });
  const r = await fetch(`${BASE}/search?${qs}`, { headers: HEADERS });
  if (!r.ok) throw new Error(`Map search failed (${r.status})`);
  return ((await r.json()) as Raw[]).map(toPlace);
}

/** The street address at a point (for "I'm here now"). */
export async function addressAt(lat: number, lon: number): Promise<{ address: string | null; town: string | null }> {
  const qs = new URLSearchParams({ lat: String(lat), lon: String(lon), format: 'jsonv2', addressdetails: '1', zoom: '18' });
  const r = await fetch(`${BASE}/reverse?${qs}`, { headers: HEADERS });
  if (!r.ok) return { address: null, town: null };
  const p = toPlace((await r.json()) as Raw);
  return { address: p.address, town: p.town };
}

// Common Spanish street abbreviations (Google Maps writes "C. Juan de Padilla"); OSM spells them out.
const ABBR: [RegExp, string][] = [
  [/^(c\/|c\.|cl\.?)\s*/i, 'Calle '], [/^(av\.|avda\.?)\s*/i, 'Avenida '], [/^(pl\.|pza\.?)\s*/i, 'Plaza '],
  [/^(ctra\.?)\s*/i, 'Carretera '], [/^(p[º°]|pso\.?)\s*/i, 'Paseo '],
];

/** Versions of a typed address to try in turn: as typed (abbreviations spelled out), without
 *  district parts, then just street, number and town. OSM often has no "Distrito Centro". */
export function addressTries(q: string): string[] {
  const parts = q.split(',').map((x) => x.trim()).filter(Boolean);
  if (parts.length) for (const [re, full] of ABBR) parts[0] = parts[0].replace(re, full);
  const full = parts.join(', ');
  const noDistrict = parts.filter((x) => !/^(distrito|district|barrio|barriada)\b/i.test(x)).join(', ');
  const street = /\d/.test(parts[1] ?? '') ? parts.slice(0, 2) : parts.slice(0, 1);
  const rest = parts.slice(street.length);
  const withPostcode = rest.map((x) => x.match(/^\d{4,5}\s+(.+)$/)?.[1]).find(Boolean);
  const town = withPostcode ?? rest.find((x) => !/^(distrito|district|barrio|barriada)\b/i.test(x) && !/\d/.test(x));
  const short = town ? [...street, town].join(', ') : '';
  return [...new Set([full, noDistrict, short].filter((x) => x.length >= 6))];
}

/**
 * A street address typed by the person, for adding a brewery they're not at. Any country (it used
 * to search the US only, so an address in Málaga was never found). When we know where the person
 * is, results near them come first (viewbox without bounded only ranks, it doesn't filter).
 * At most 3 searches, a second apart (Nominatim's limit is 1 a second).
 */
export async function geocodeAddress(q: string, near?: { lat: number; lon: number } | null): Promise<OsmPlace[]> {
  const tries = addressTries(q);
  for (let i = 0; i < tries.length; i++) {
    if (i > 0) await new Promise((ok) => setTimeout(ok, 1100));
    const qs = new URLSearchParams({ q: tries[i], format: 'jsonv2', addressdetails: '1', limit: '3' });
    if (near) {
      const d = 0.45;
      qs.set('viewbox', [near.lon - d, near.lat + d, near.lon + d, near.lat - d].join(','));
    }
    const r = await fetch(`${BASE}/search?${qs}`, { headers: HEADERS });
    if (!r.ok) throw new Error(`Address search failed (${r.status})`);
    const seen = new Set<string>();
    const hits = ((await r.json()) as Raw[]).map(toPlace)
      .filter((p) => { const k = p.address ?? p.osm; if (seen.has(k)) return false; seen.add(k); return true; });
    if (hits.length) return hits;
  }
  return [];
}
