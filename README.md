# SketchSpike CI mirror

Public, sources-only mirror of the private SketchSpike repo —
its only job is to run the macOS build workflow
(.github/workflows/build-sketchspike.yml), which produces the
unsigned SketchSpike.app artifact that the private pipeline
signs and uploads to TestFlight. No signing material, no
provisioning profiles, no secrets live here.
