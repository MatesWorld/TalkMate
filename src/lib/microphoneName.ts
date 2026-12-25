/**
 * The names to show for `names`, in order. Windows names a microphone after
 * its input and then its device, as in "Microphone (Realtek High Definition
 * Audio)". Only the device tells them apart, so it shows alone, unless two
 * inputs share one. Other systems name just the device.
 */
export function microphoneNames(names: string[], os: string): string[] {
  if (os !== "windows") return names;
  const devices = names.map((name) => name.match(/^[^(]+ \((.+)\)$/)?.[1]);
  return names.map((name, index) => {
    const device = devices[index];
    return device && devices.filter((other) => other === device).length === 1
      ? device
      : name;
  });
}
