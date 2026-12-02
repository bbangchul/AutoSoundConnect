"""Build signed Apple Shortcuts for the Mac player and iPhone listening button."""
import plistlib
import subprocess
import tempfile
from pathlib import Path
from uuid import uuid4


def identifier():
    return str(uuid4()).upper()


def action(name, **parameters):
    return {"WFWorkflowActionIdentifier": "is.workflow.actions." + name,
            "WFWorkflowActionParameters": parameters}


def output(uid):
    return {"Type": "ActionOutput", "OutputUUID": uid, "OutputName": "Result"}


def attachment(value):
    return {"Value": value, "WFSerializationType": "WFTextTokenAttachment"}


def text_with_suffix(uid, suffix):
    return {"WFSerializationType": "WFTextTokenString",
            "Value": {"string": "\ufffc" + suffix, "attachmentsByRange": {"{0, 1}": output(uid)}}}


def conditional(uid, match, yes, no, condition=4):
    group = identifier()
    return [action("conditional", GroupingIdentifier=group, WFControlFlowMode=0, WFCondition=condition,
                   WFInput={"Type": "Variable", "Variable": attachment(output(uid))},
                   WFConditionalActionString=match), *yes,
            action("conditional", GroupingIdentifier=group, WFControlFlowMode=1), *no,
            action("conditional", GroupingIdentifier=group, WFControlFlowMode=2)]


def playback(command):
    return action("pausemusic", WFPlayPauseBehavior=command)


def build(name, actions, questions=()):
    root = Path(__file__).resolve().parent
    destination = root / "build" / (name + ".shortcut")
    destination.parent.mkdir(exist_ok=True)
    workflow = {"WFWorkflowName": name, "WFWorkflowActions": actions,
                "WFWorkflowTypes": [], "WFWorkflowInputContentItemClasses": ["WFStringContentItem", "WFGenericFileContentItem"],
                "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4274264319, "WFWorkflowIconGlyphNumber": 61440},
                "WFWorkflowImportQuestions": list(questions)}
    with tempfile.TemporaryDirectory() as temp:
        source = Path(temp) / destination.name
        source.write_bytes(plistlib.dumps(workflow))
        signed = Path(temp) / "signed.shortcut"
        subprocess.run(["shortcuts", "sign", "--mode", "anyone", "--input", source, "--output", signed], check=True)
        signed.replace(destination)
    return destination


def build_mac():
    text = identifier()
    # The bundled input files contain a single command followed by a line ending.
    actions = [action("detect.text", WFInput=attachment({"Type": "ExtensionInput"}), UUID=text)]
    actions += conditional(text, "play", [playback("Play")],
                           conditional(text, "pause", [playback("Pause")], [], condition=99), condition=99)
    return build("XM5 Mac 재생 제어", actions)


def build_phone():
    base, group = identifier(), identifier()
    titles = ["iPhone에서 듣기", "Mac에서 듣기"]
    actions = [action("gettext", WFTextActionText="MAC_PAIRING_URL", UUID=base),
               action("choosefrommenu", WFControlFlowMode=0, GroupingIdentifier=group,
                      WFMenuPrompt="XM5로 들을 기기", WFMenuItems=titles)]
    for mode, title in zip(("iphone", "mac"), titles):
        actions.append(action("choosefrommenu", WFControlFlowMode=1, GroupingIdentifier=group, WFMenuItemTitle=title))
        if mode == "mac":
            actions.append(playback("Pause"))
        reply, text = identifier(), identifier()
        actions += [action("downloadurl", WFURL=text_with_suffix(base, "/" + mode),
                           WFHTTPMethod="POST", UUID=reply),
                    action("detect.text", WFInput=attachment(output(reply)), UUID=text)]
        actions += conditional(text, "OK", [playback("Play")] if mode == "iphone" else [],
                               [action("showresult", Text=attachment(output(text)))])
    actions.append(action("choosefrommenu", WFControlFlowMode=2, GroupingIdentifier=group))
    question = {"ActionIndex": 0, "Category": "Parameter", "ParameterKey": "WFTextActionText",
                "Text": "Mac 메뉴에서 ‘단축어 연결 주소 복사’를 누르고 붙여넣으세요.", "DefaultValue": ""}
    return build("XM5 이 기기에서 듣기", actions, [question])


if __name__ == "__main__":
    print(build_mac())
    print(build_phone())
