-- Breweries near a nightly city (Aubrey, Dec 16). The monthly Overture load used to hide every
-- Overture brewery within 50 miles of a nightly city (status 'city_guide'), on the idea that the
-- city's registry already lists them. The registries are small (Orlando 30 venues), so ~300 real
-- breweries were hidden, e.g. Titusville's. Now an Overture brewery is hidden only when it is a
-- registry venue's copy: in the same building (40 m) or the same first name word within 2 km.

create or replace function is_registry_copy(p_name text, p_loc geography) returns boolean
language sql stable set search_path = public as $$
  select exists (
    select 1 from venues r
     where r.market_id not like 'us-%' and r.status in ('active', 'check') and r.location is not null
       and (st_dwithin(r.location, p_loc, 40)
            or (st_dwithin(r.location, p_loc, 2000)
                and lower(split_part(regexp_replace(r.name, '^the ', '', 'i'), ' ', 1))
                  = lower(split_part(regexp_replace(p_name, '^the ', '', 'i'), ' ', 1)))));
$$;

-- Called by pipeline/overture_breweries.py after each monthly load, in place of the 50-mile rule.
create or replace function hide_registry_copies() returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update venues v set status = 'city_guide', updated_at = now()
   where v.id like 'ov-%' and v.status = 'active' and v.location is not null
     and v.added_by is null and not (v.overrides ? 'status')
     and is_registry_copy(v.name, v.location);
  get diagnostics n = row_count;
  return n;
end;
$$;
revoke execute on function hide_registry_copies() from public, anon, authenticated;

-- One-off: show the hidden ones that aren't registry copies, except these, which stay hidden:
-- not breweries (distributors, distilleries, a kombucha brand, a beer club, an ale-trail page,
-- people, shops) or a second Overture copy of a brewery that is being shown.
update venues v set status = 'active', updated_at = now()
 where v.status = 'city_guide' and v.location is not null
   and not is_registry_copy(v.name, v.location)
   and v.id not in ('ov-47551a93467f4fc8',   -- Playalinda, 305 S Washington (Hardware Store's address)
                    'ov-63412149099348fd',   -- Hydrosaurus, no street address (502 Josephine is shown)
                    'ov-60666d60591a43b7',   -- Double Branch Artisanal Ales (Double Branch Brewing is shown)
                    'ov-166579a473074327',   -- Krueger City (Krueger Brewing is shown)
                    'ov-4917b23b3b734ec8')   -- Pee-Pa's Garage Hatchet Barn (Pee-Pa's Garage Craft Brewery is shown)
   and v.name not in ('Carolina Beverage Group', 'Darrell Jackson', 'Events at HoB', 'Florida Cane Distillery',
                      'Good Liquid Distilling Company', 'Great Southern Beverages', 'Keg Connect',
                      'Micro Man Distributors, Inc.', 'Peak Visual Media CLT', 'The Sneaker Movement', 'Lonny''s World',
                      'SpringWater Spirits', 'Summit Seltzer', 'The Dunedin Woodwright', 'Flobucha', 'Guava Grill',
                      'El Catador Club', 'Birrieria Loera', 'New World Tampa', 'Sunshine State Fl Lager',
                      'Tampa Bay Ale Trail', 'Tampa Beer Works - Closed');
