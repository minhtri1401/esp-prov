/// A fake provisioning device for tests and demos, no hardware needed.
///
/// `FakeProvDevice` is a `ProvTransport`, so it goes wherever a real transport
/// does: pass it to `EspSession.open`.
///
/// **Experimental:** this library may change in any release. Use it in tests
/// and demos, never in production. Its randomness is fixed, so it offers no
/// security.
library;

export 'src/testing/fake_access_point.dart' show FakeAccessPoint;
export 'src/testing/fake_prov_device.dart' show FakeProvDevice;
