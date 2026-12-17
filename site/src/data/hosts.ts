/**
 * Every host the app contacts, from the README's "Network and privacy" table, in its order.
 * Host names stay as written (mono, untranslated); "when" and "what is sent" are translation
 * keys whose English matches the README. tests/sections.test.ts checks the count and the hosts.
 * Apple's row is a service, not a host name: CLGeocoder names the place for "current location"
 * weather (Sources/TimeWeatherKit/WeatherService.swift, resolvePlaceName).
 */
export interface HostRow {
  id: 'forecast' | 'geocoding' | 'appleGeocoding' | 'ipify' | 'github' | 'ping';
  /** The host as the README writes it. */
  host: string;
  /** Short label shown above the host, where the host alone does not say what it is. */
  labelKey?: string;
  whenKey: string;
  sentKey: string;
}

const row = (id: HostRow['id'], host: string, labelKey?: string): HostRow => ({
  id,
  host,
  labelKey,
  whenKey: `privacy.hosts.${id}.when`,
  sentKey: `privacy.hosts.${id}.sent`,
});

export const HOSTS: readonly HostRow[] = [
  row('forecast', 'api.open-meteo.com'),
  row('geocoding', 'geocoding-api.open-meteo.com'),
  row('appleGeocoding', 'Apple', 'privacy.hosts.appleGeocoding.label'),
  row('ipify', 'api.ipify.org'),
  row('github', 'api.github.com'),
  row('ping', '1.1.1.1', 'privacy.hosts.ping.label'),
];
