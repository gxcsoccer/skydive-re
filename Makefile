.PHONY: build app run selftest mock-e2e doctor fixture clean

build:
	swift build -c release

app:
	./scripts/build-app.sh

run:
	./run.sh

selftest:
	swift run skydive --selftest

mock-e2e:
	swift run skydive --mock-e2e

doctor:
	swift run skydive --doctor --online

fixture:
	mkdir -p build
	swiftc -O Tests/FixtureApp.swift -o build/SkydiveFixture

clean:
	rm -rf .build dist build
