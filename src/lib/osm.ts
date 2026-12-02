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
  return a.city || a.town || a.village || a.suburb || a.hamlet || null;
}

function toPlace(r: Raw): OsmPlace {
  const a = r.address ?? {};
  const street = [a.house_number, a.road].filter(Boolean).join(' ');
  const t = town(a);
  return {
    osm: `${r.osm_type}/${r.osm_id}`,
    name: r.name || r.display_name.split(',')[0],
    address: [street, t, a.state].filter(Boolean).join(', ') || null,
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

/** A street address typed by the person (US), for adding a brewery they're not at. */
export async function geocodeAddress(q: string): Promise<OsmPlace[]> {
  const qs = new URLSearchParams({ q, format: 'jsonv2', addressdetails: '1', limit: '3', countrycodes: 'us' });
  const r = await fetch(`${BASE}/search?${qs}`, { headers: HEADERS });
  if (!r.ok) throw new Error(`Address search failed (${r.status})`);
  return ((await r.json()) as Raw[]).map(toPlace);
}
