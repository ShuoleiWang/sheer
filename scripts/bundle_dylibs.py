#!/usr/bin/env python3
"""Copies every non-system library the app links (FFmpeg and what FFmpeg links) into
Contents/Frameworks and points all references at the copies, so the app runs without Homebrew."""
import os, shutil, subprocess, sys

app = sys.argv[1]
frameworks = os.path.join(app, "Contents", "Frameworks")
exe = os.path.join(app, "Contents", "MacOS", "Sheer")
os.makedirs(frameworks, exist_ok=True)

def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout

def deps(path):
    lines = run("otool", "-L", path).splitlines()[1:]
    return [l.strip().split(" (")[0] for l in lines if l.strip()]

def rpaths(path):
    out, lines = [], run("otool", "-l", path).splitlines()
    for i, l in enumerate(lines):
        if "LC_RPATH" in l:
            for m in lines[i:i + 4]:
                if m.strip().startswith("path "):
                    out.append(m.strip()[5:].split(" (offset")[0])
    return out

def system(dep):
    return dep.startswith("/usr/lib/") or dep.startswith("/System/")

def resolve(dep, origin):
    here = os.path.dirname(origin)
    if dep.startswith("@rpath/"):
        name = dep[len("@rpath/"):]
        for base in rpaths(origin) + [here, "/opt/homebrew/lib"]:
            cand = os.path.join(base.replace("@loader_path", here), name)
            if os.path.exists(cand):
                return os.path.realpath(cand)
        return None
    if dep.startswith("@loader_path/"):
        cand = os.path.join(here, dep[len("@loader_path/"):])
        return os.path.realpath(cand) if os.path.exists(cand) else None
    if dep.startswith("@"):
        return None
    return os.path.realpath(dep) if os.path.exists(dep) else None

copied = {}                      # real path -> name in Frameworks
queue = [(exe, exe)]             # (file inside the bundle, where it came from)
while queue:
    target, origin = queue.pop()
    own = os.path.basename(target)
    for dep in deps(origin):
        if system(dep) or os.path.basename(dep) == own and target != exe:
            continue
        real = resolve(dep, origin)
        if not real:
            if not dep.startswith("@"):
                print("warning: cannot find", dep, "needed by", origin)
            continue
        name = os.path.basename(dep)
        if real not in copied:
            copied[real] = name
            dest = os.path.join(frameworks, name)
            shutil.copy2(real, dest)
            os.chmod(dest, 0o755)
            run("install_name_tool", "-id", "@rpath/" + name, dest)
            queue.append((dest, real))
        subprocess.run(["install_name_tool", "-change", dep, "@rpath/" + copied[real], target],
                       check=True, capture_output=True)

subprocess.run(["install_name_tool", "-add_rpath", "@executable_path/../Frameworks", exe], capture_output=True)
for name in copied.values():
    lib = os.path.join(frameworks, name)
    subprocess.run(["install_name_tool", "-add_rpath", "@loader_path", lib], capture_output=True)
    subprocess.run(["codesign", "--force", "-s", "-", lib], check=True, capture_output=True)
size = sum(os.path.getsize(os.path.join(frameworks, n)) for n in copied.values())
print(f"bundled {len(copied)} libraries, {size / 1e6:.0f} MB")
