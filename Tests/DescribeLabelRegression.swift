extension MaintenanceSmoke {
    static func verifyDescribeLabel() {
        let tab = DesktopInspectorTab.describe
        check(tab.title(in: .simplifiedChinese) == "资源描述", "the Describe label is shared in Simplified Chinese")
        check(tab.title(in: .english) == "Describe", "the Describe label keeps the English Kubernetes term")
        check(tab.rawValue == "Describe" && DesktopInspectorTab(rawValue: "Describe") == tab,
              "the underlying tab identifier stays stable in both languages")
        check(DesktopInspectorTab.yaml.title(in: .simplifiedChinese) == "YAML", "the companion YAML format retains its label")
        check(CommandPreset.describePod.kubectlArguments(resource: "worker", container: "", number: "") == ["describe", "pod/worker"],
              "localizing the label preserves the kubectl verb and target")
        print("PASS shared Describe label, stable identifier and kubectl command")
    }
}
