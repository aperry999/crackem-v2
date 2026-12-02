import { useEffect, useState } from 'react';
import { View } from 'react-native';

import { NearbyMap } from '@/components/nearby-map';
import { Segmented } from '@/components/segmented';
import { ThemedText } from '@/components/themed-text';
import { Eyebrow, Screen, Title } from '@/components/ui';
import { VenueRow } from '@/components/venue-row';
import { nearbyVenues, type NearbyVenue } from '@/lib/api';
import { supabaseConfigured } from '@/lib/supabase';
import { useLocation } from '@/lib/use-location';

export default function Nearby() {
  const { coords, denied } = useLocation();
  const [venues, setVenues] = useState<NearbyVenue[]>([]);
  const [view, setView] = useState<'list' | 'map'>('list');
  useEffect(() => {
    if (coords && supabaseConfigured) nearbyVenues(coords.lat, coords.lon, 25).then(setVenues).catch(() => {});
  }, [coords]);
  return (
    <Screen>
      <View style={{ gap: 4 }}>
        <Eyebrow>CLOSEST FIRST</Eyebrow>
        <Title>Nearby</Title>
      </View>
      <Segmented label="Show as" value={view} onChange={setView}
        options={[{ value: 'list', label: 'List' }, { value: 'map', label: 'Map' }]} />
      {denied && <ThemedText themeColor="textSecondary">Location is off, so this is centered on downtown Orlando.</ThemedText>}
      {view === 'map'
        ? (coords && <NearbyMap coords={coords} />)
        : venues.map((v, i) => <VenueRow key={v.venue_id} venue={v} alt={i % 2 === 1} />)}
    </Screen>
  );
}
