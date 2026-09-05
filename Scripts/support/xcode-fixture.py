"""Write a minimal but real iOS Xcode project: one app target, one XCTest target.

Phase 15's acceptance check needs an `.xcodeproj` that genuinely builds, runs on a simulator and
has tests that genuinely fail — and it must not depend on whatever happens to be checked out on
the machine. Generating the project is the only way to get all three. The pbxproj format is
stable and documented by example; every object here is one Xcode itself would write.

Usage: python3 xcode-fixture.py <directory>
"""

import os, sys

ROOT = sys.argv[1]
NAME = "Fixture"
BUNDLE = "com.airobot.xcodefixture"


def oid(n):
    """A pbxproj object identifier: 24 uppercase hex digits, unique within the file."""
    return "A1B2C3%018X" % n


IDS = {key: oid(index) for index, key in enumerate([
    "project", "mainGroup", "productsGroup", "appGroup", "testsGroup",
    "appTarget", "testTarget", "appProduct", "testProduct",
    "appSource", "testSource", "appSourceBuild", "testSourceBuild",
    "appSourcesPhase", "testSourcesPhase", "appFrameworksPhase", "testFrameworksPhase",
    "projectConfigList", "appConfigList", "testConfigList",
    "projectDebug", "projectRelease", "appDebug", "appRelease", "testDebug", "testRelease",
    "targetDependency", "containerProxy",
], start=1)}

os.makedirs(os.path.join(ROOT, NAME), exist_ok=True)
os.makedirs(os.path.join(ROOT, NAME + "Tests"), exist_ok=True)
os.makedirs(os.path.join(ROOT, NAME + ".xcodeproj", "xcshareddata", "xcschemes"), exist_ok=True)

with open(os.path.join(ROOT, NAME, "AppDelegate.swift"), "w") as f:
    f.write('''import UIKit

/// The whole app: one screen that names itself, so the robot can prove it is the thing running.
final class ViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white
        let label = UILabel()
        label.text = "Fixture Running"
        label.textColor = .black
        label.font = .systemFont(ofSize: 24, weight: .semibold)
        label.accessibilityIdentifier = "fixture.banner"
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = ViewController()
        window.makeKeyAndVisible()
        self.window = window
        return true
    }
}
''')

with open(os.path.join(ROOT, NAME + "Tests", "FixtureTests.swift"), "w") as f:
    f.write('''import XCTest

/// Two of these fail on purpose: a report that says "2 failed" has to be right about which two.
final class FixtureTests: XCTestCase {
    func testAdditionWorks() {
        XCTAssertEqual(2 + 2, 4)
    }

    func testAdditionIsWrong() {
        XCTAssertEqual(2 + 2, 5, "two plus two is not five")
    }

    func testSubtractionIsWrong() {
        XCTAssertEqual(5 - 1, 3)
    }
}
''')

COMMON = """
				CODE_SIGNING_ALLOWED = NO;
				CODE_SIGNING_REQUIRED = NO;
				CODE_SIGN_IDENTITY = "";
				IPHONEOS_DEPLOYMENT_TARGET = 16.0;
				SDKROOT = iphoneos;
				SWIFT_VERSION = 5.0;
				TARGETED_DEVICE_FAMILY = 1;
"""

pbx = """// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{
	}};
	objectVersion = 56;
	objects = {{

/* Begin PBXBuildFile section */
		{appSourceBuild} /* AppDelegate.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {appSource} /* AppDelegate.swift */; }};
		{testSourceBuild} /* FixtureTests.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {testSource} /* FixtureTests.swift */; }};
/* End PBXBuildFile section */

/* Begin PBXContainerItemProxy section */
		{containerProxy} /* PBXContainerItemProxy */ = {{
			isa = PBXContainerItemProxy;
			containerPortal = {project} /* Project object */;
			proxyType = 1;
			remoteGlobalIDString = {appTarget};
			remoteInfo = {name};
		}};
/* End PBXContainerItemProxy section */

/* Begin PBXFileReference section */
		{appProduct} /* {name}.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = {name}.app; sourceTree = BUILT_PRODUCTS_DIR; }};
		{testProduct} /* {name}Tests.xctest */ = {{isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = {name}Tests.xctest; sourceTree = BUILT_PRODUCTS_DIR; }};
		{appSource} /* AppDelegate.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = AppDelegate.swift; sourceTree = "<group>"; }};
		{testSource} /* FixtureTests.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = FixtureTests.swift; sourceTree = "<group>"; }};
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
		{appFrameworksPhase} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{testFrameworksPhase} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
		{mainGroup} = {{
			isa = PBXGroup;
			children = (
				{appGroup} /* {name} */,
				{testsGroup} /* {name}Tests */,
				{productsGroup} /* Products */,
			);
			sourceTree = "<group>";
		}};
		{productsGroup} /* Products */ = {{
			isa = PBXGroup;
			children = (
				{appProduct} /* {name}.app */,
				{testProduct} /* {name}Tests.xctest */,
			);
			name = Products;
			sourceTree = "<group>";
		}};
		{appGroup} /* {name} */ = {{
			isa = PBXGroup;
			children = (
				{appSource} /* AppDelegate.swift */,
			);
			path = {name};
			sourceTree = "<group>";
		}};
		{testsGroup} /* {name}Tests */ = {{
			isa = PBXGroup;
			children = (
				{testSource} /* FixtureTests.swift */,
			);
			path = {name}Tests;
			sourceTree = "<group>";
		}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
		{appTarget} /* {name} */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {appConfigList} /* Build configuration list for PBXNativeTarget "{name}" */;
			buildPhases = (
				{appSourcesPhase} /* Sources */,
				{appFrameworksPhase} /* Frameworks */,
			);
			buildRules = (
			);
			dependencies = (
			);
			name = {name};
			productName = {name};
			productReference = {appProduct} /* {name}.app */;
			productType = "com.apple.product-type.application";
		}};
		{testTarget} /* {name}Tests */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {testConfigList} /* Build configuration list for PBXNativeTarget "{name}Tests" */;
			buildPhases = (
				{testSourcesPhase} /* Sources */,
				{testFrameworksPhase} /* Frameworks */,
			);
			buildRules = (
			);
			dependencies = (
				{targetDependency} /* PBXTargetDependency */,
			);
			name = {name}Tests;
			productName = {name}Tests;
			productReference = {testProduct} /* {name}Tests.xctest */;
			productType = "com.apple.product-type.bundle.unit-test";
		}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
		{project} /* Project object */ = {{
			isa = PBXProject;
			attributes = {{
				BuildIndependentTargetsInParallel = 1;
				LastSwiftUpdateCheck = 1500;
				LastUpgradeCheck = 1500;
				TargetAttributes = {{
					{appTarget} = {{
						CreatedOnToolsVersion = 15.0;
					}};
					{testTarget} = {{
						CreatedOnToolsVersion = 15.0;
						TestTargetID = {appTarget};
					}};
				}};
			}};
			buildConfigurationList = {projectConfigList} /* Build configuration list for PBXProject "{name}" */;
			compatibilityVersion = "Xcode 14.0";
			developmentRegion = en;
			hasScannedForEncodings = 0;
			knownRegions = (
				en,
				Base,
			);
			mainGroup = {mainGroup};
			productRefGroup = {productsGroup} /* Products */;
			projectDirPath = "";
			projectRoot = "";
			targets = (
				{appTarget} /* {name} */,
				{testTarget} /* {name}Tests */,
			);
		}};
/* End PBXProject section */

/* Begin PBXSourcesBuildPhase section */
		{appSourcesPhase} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{appSourceBuild} /* AppDelegate.swift in Sources */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{testSourcesPhase} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{testSourceBuild} /* FixtureTests.swift in Sources */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXSourcesBuildPhase section */

/* Begin PBXTargetDependency section */
		{targetDependency} /* PBXTargetDependency */ = {{
			isa = PBXTargetDependency;
			target = {appTarget} /* {name} */;
			targetProxy = {containerProxy} /* PBXContainerItemProxy */;
		}};
/* End PBXTargetDependency section */

/* Begin XCBuildConfiguration section */
		{projectDebug} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_ENABLE_MODULES = YES;
				ENABLE_TESTABILITY = YES;
				GCC_OPTIMIZATION_LEVEL = 0;
				ONLY_ACTIVE_ARCH = YES;
				SWIFT_OPTIMIZATION_LEVEL = "-Onone";{common}			}};
			name = Debug;
		}};
		{projectRelease} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_ENABLE_MODULES = YES;
				SWIFT_COMPILATION_MODE = wholemodule;{common}			}};
			name = Release;
		}};
		{appDebug} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
				GENERATE_INFOPLIST_FILE = YES;
				INFOPLIST_KEY_UILaunchScreen_Generation = YES;
				INFOPLIST_KEY_UISupportedInterfaceOrientations = UIInterfaceOrientationPortrait;
				PRODUCT_BUNDLE_IDENTIFIER = {bundle};
				PRODUCT_NAME = "$(TARGET_NAME)";
				SWIFT_EMIT_LOC_STRINGS = YES;
			}};
			name = Debug;
		}};
		{appRelease} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
				GENERATE_INFOPLIST_FILE = YES;
				INFOPLIST_KEY_UILaunchScreen_Generation = YES;
				INFOPLIST_KEY_UISupportedInterfaceOrientations = UIInterfaceOrientationPortrait;
				PRODUCT_BUNDLE_IDENTIFIER = {bundle};
				PRODUCT_NAME = "$(TARGET_NAME)";
				SWIFT_EMIT_LOC_STRINGS = YES;
			}};
			name = Release;
		}};
		{testDebug} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				BUNDLE_LOADER = "$(TEST_HOST)";
				GENERATE_INFOPLIST_FILE = YES;
				PRODUCT_BUNDLE_IDENTIFIER = {bundle}.tests;
				PRODUCT_NAME = "$(TARGET_NAME)";
				TEST_HOST = "$(BUILT_PRODUCTS_DIR)/{name}.app/{name}";
			}};
			name = Debug;
		}};
		{testRelease} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				BUNDLE_LOADER = "$(TEST_HOST)";
				GENERATE_INFOPLIST_FILE = YES;
				PRODUCT_BUNDLE_IDENTIFIER = {bundle}.tests;
				PRODUCT_NAME = "$(TARGET_NAME)";
				TEST_HOST = "$(BUILT_PRODUCTS_DIR)/{name}.app/{name}";
			}};
			name = Release;
		}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
		{projectConfigList} /* Build configuration list for PBXProject "{name}" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{projectDebug} /* Debug */,
				{projectRelease} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{appConfigList} /* Build configuration list for PBXNativeTarget "{name}" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{appDebug} /* Debug */,
				{appRelease} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{testConfigList} /* Build configuration list for PBXNativeTarget "{name}Tests" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{testDebug} /* Debug */,
				{testRelease} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
/* End XCConfigurationList section */
	}};
	rootObject = {project} /* Project object */;
}}
""".format(name=NAME, bundle=BUNDLE, common=COMMON, **IDS)

with open(os.path.join(ROOT, NAME + ".xcodeproj", "project.pbxproj"), "w") as f:
    f.write(pbx)

# A shared scheme, so `xcodebuild -list` reports one rather than autocreating something.
scheme = """<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "1500" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{appTarget}"
               BuildableName = "{name}.app"
               BlueprintName = "{name}"
               ReferencedContainer = "container:{name}.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "" selectedLauncherIdentifier = "Xcode.IDEFoundation.Launcher.PosixSpawn" shouldUseLaunchSchemeArgsEnv = "YES">
      <Testables>
         <TestableReference skipped = "NO">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{testTarget}"
               BuildableName = "{name}Tests.xctest"
               BlueprintName = "{name}Tests"
               ReferencedContainer = "container:{name}.xcodeproj">
            </BuildableReference>
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "" selectedLauncherIdentifier = "Xcode.IDEFoundation.Launcher.PosixSpawn" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{appTarget}"
            BuildableName = "{name}.app"
            BlueprintName = "{name}"
            ReferencedContainer = "container:{name}.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction buildConfiguration = "Release" shouldUseLaunchSchemeArgsEnv = "YES" savedToolIdentifier = "" useCustomWorkingDirectory = "NO" debugDocumentVersioning = "YES">
   </ProfileAction>
   <AnalyzeAction buildConfiguration = "Debug">
   </AnalyzeAction>
   <ArchiveAction buildConfiguration = "Release" revealArchiveInOrganizer = "YES">
   </ArchiveAction>
</Scheme>
""".format(name=NAME, **IDS)

with open(os.path.join(ROOT, NAME + ".xcodeproj", "xcshareddata", "xcschemes", NAME + ".xcscheme"), "w") as f:
    f.write(scheme)

print(os.path.join(ROOT, NAME + ".xcodeproj"))
