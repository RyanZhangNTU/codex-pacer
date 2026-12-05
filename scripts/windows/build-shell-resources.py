"""Package authoritative catalogs and browser programs for the WPF host."""
import argparse,json
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]


def check_provider_icons():
    # WPF embeds the shared files directly under Assets/Providers.
    sources = ROOT / "native/Sources/PacerCore/Resources"
    for name in ("provider-grok-build.png", "provider-grok-build-outline.png",
                 "provider-minimax-code.png", "provider-minimax-code-outline.png"):
        if not (sources / name).read_bytes().startswith(b"\x89PNG\r\n\x1a\n"):
            raise SystemExit("Invalid provider icon: " + name)


def outputs():
    for language in ("en","zh-Hans"):
        catalog=json.loads((ROOT/f"windows/EngineSupport/Resources/Localization/Catalogs/{language}.json").read_text(encoding="utf8"))
        yield ROOT/f"windows/Desktop/Assets/Localization/{language}.json", {"schemaVersion":1,"language":language,"strings":catalog["strings"]}
    resources=ROOT/"native/Sources/PacerCore/Resources"
    yield ROOT/"windows/Desktop/Assets/Web/deepseek-scripts.json", {"schemaVersion":1,"origin":"https://platform.deepseek.com/",
        "summaryScript":(resources/"deepseek-summary.js").read_text(encoding="utf8"),
        "signedInScript":(resources/"deepseek-session-fingerprint.js").read_text(encoding="utf8")}
    yield ROOT/"windows/Desktop/Assets/Web/workbuddy-scripts.json", {"schemaVersion":1,
        "summaryScript":(resources/"workbuddy-account-credits.js").read_text(encoding="utf8")}
if __name__=="__main__":
    parser=argparse.ArgumentParser();parser.add_argument("--check",action="store_true");args=parser.parse_args()
    check_provider_icons()
    for path,value in outputs():
        data=json.dumps(value,ensure_ascii=False,sort_keys=True,indent=2)+"\n"
        if args.check:
            if not path.is_file() or path.read_text(encoding="utf8")!=data: raise SystemExit("WPF resources differ from shared sources: "+path.name)
        else:
            path.parent.mkdir(parents=True,exist_ok=True);path.write_text(data,encoding="utf8")
    print("WPF resources match the shared sources.")
