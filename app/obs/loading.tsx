/**
 * While the overlay loads, OBS must show nothing. Without this file the
 * site-wide app/loading.tsx (a full-screen navy loader) would be the first
 * thing an OBS Browser Source paints.
 */
export default function ObsLoading() {
  return null;
}
