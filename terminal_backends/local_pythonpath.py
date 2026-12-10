"""Hermes-owned PYTHONPATH stripping for child processes. Launchers prepend the repo
root and the Hermes venv's site-packages so the backend can ``import tools``; leaked
into a child Python of a DIFFERENT version they load the backend's C extensions and
crash. Only entries proven Hermes-owned by *path provenance* are removed — never by a
cross-version heuristic. Module state (``_hermes_repo_root_aliases``, ``_in_venv``,
``_hermes_site_packages``) lives in ``terminal_backends.local`` (via :func:`_state`)
so tests monkeypatching it there keep working."""

import logging
import os
import platform
import sys
from pathlib import Path

from hermes_constants import profile_layout_root
from terminal_backends.local_env_policy import _ACTIVE_VENV_MARKER_VARS

_IS_WINDOWS = platform.system() == "Windows"

logger = logging.getLogger("terminal_backends.local")


def _state():
    """Return the ``terminal_backends.local`` module (owner of the caches)."""
    from terminal_backends import local

    return local


def _same_path(left: Path, right: Path) -> bool:
    """Compare path spellings with host filesystem case semantics."""
    return [os.path.normcase(p) for p in left.parts] == [os.path.normcase(p) for p in right.parts]


def _build_hermes_repo_root_aliases(
    resolved_root: Path, lexical_root: Path, configured_home: Path,
) -> tuple[Path, ...]:
    """Exact repo-root spellings emitted by Hermes launchers. Mirrors
    ``gateway_windows._preserve_hermes_home_path`` (physical path under the resolved
    HERMES_HOME -> configured spelling) so a junction-backed install matches without
    treating arbitrary HERMES_HOME descendants as Hermes-owned. A repo-level junction
    (possibly cross-drive) is accepted only when a strict resolve proves
    <root>/<repo dirname> is the physical root (fail-closed)."""
    candidates = [resolved_root, lexical_root]
    # Profile re-home: with --profile the configured home is <root>/profiles/<name>
    # and the repo lives beside the profiles dir (as get_default_hermes_root() does).
    home_candidates = [configured_home]
    if (root := profile_layout_root(configured_home)) != configured_home:
        home_candidates.append(root)
    for home in home_candidates:
        try:
            resolved_home = home.resolve()
            home_key = os.path.normcase(str(resolved_home))
            if os.path.commonpath([home_key, os.path.normcase(str(resolved_root))]) == home_key:
                candidates.append(home / os.path.relpath(str(resolved_root), str(resolved_home)))
        except (OSError, ValueError):
            pass
    # Repo-level junction recovery (commonpath raises across drives, so the
    # home-relative mapping above cannot express a cross-drive link).
    for home in home_candidates:
        repo_candidate = home / resolved_root.name
        try:
            if repo_candidate.resolve(strict=True) == resolved_root.resolve(strict=True):
                candidates.append(repo_candidate)
        except OSError:
            pass
    aliases: list[Path] = []
    for candidate in candidates:
        if not any(_same_path(candidate, existing) for existing in aliases):
            aliases.append(candidate)
    return tuple(aliases)


def _validated_runtime_venv(env: dict) -> Path | None:
    """Producer-owned runtime venv, or None: PM's committed generation, else a sealed
    payload's shipped venv (its interpreter is not a venv, so ``_in_venv`` misses it),
    else VIRTUAL_ENV. The variable alone is not provenance (users carry unrelated
    venvs): require the legacy Windows base-Python producer's exact ``<repo>/venv``
    layout AND a real ``pyvenv.cfg``."""
    from pm.environments import payload_venv, runtime_facts_path, selected_venv

    from hermes_cli._startup_fast import project_root_str
    root = Path(project_root_str())
    if runtime_facts_path(root).is_file():
        return selected_venv(root)
    try:
        shipped = payload_venv(root)
    except (RuntimeError, OSError):  # a manifest that escapes its root reads as "not a payload"
        shipped = None
    # Require the real venv, as the VIRTUAL_ENV branch does: a stray manifest.json beside a
    # checkout must not hand back a phantom path that shadows the user's own venv.
    if shipped is not None and (shipped / "pyvenv.cfg").is_file():
        return shipped
    candidate = Path(env.get("VIRTUAL_ENV") or "")
    if not env.get("VIRTUAL_ENV") or not any(
            _same_path(candidate, root / "venv") for root in _state()._hermes_repo_root_aliases):
        return None
    try:
        return candidate if (candidate / "pyvenv.cfg").is_file() else None
    except OSError:
        return None


def _get_hermes_site_packages(env: dict) -> list[Path]:
    """Exact site-packages dirs owned by the Hermes runtime (cached):
    ``site.getsitepackages()`` with a ``sys.prefix`` fallback, plus a validated
    Windows base-interpreter launch's ``VIRTUAL_ENV/Lib/site-packages``."""
    local = _state()
    if local._hermes_site_packages is None:
        result: list[Path] = []
        if local._in_venv:
            try:
                import site
                result.extend(Path(sp) for sp in site.getsitepackages())
            except Exception:
                pass
            if not result:
                pyver = f"python{sys.version_info[0]}.{sys.version_info[1]}"
                result.append(Path(sys.prefix) / "Lib" / "site-packages" if _IS_WINDOWS
                              else Path(sys.prefix) / "lib" / pyver / "site-packages")
        local._hermes_site_packages = list(result)
    result = list(local._hermes_site_packages)

    runtime_venv = _validated_runtime_venv(env)
    if runtime_venv is not None:
        from pm.environments import site_packages
        runtime_site_packages = site_packages(runtime_venv)
        if not any(_same_path(runtime_site_packages, existing) for existing in result):
            result.append(runtime_site_packages)
    return result


def _strip_hermes_owned_pythonpath_and_runtime_markers(env: dict) -> None:
    """Strip Hermes-owned PYTHONPATH entries, then the runtime marker vars. Order is
    load-bearing: PYTHONPATH filtering runs BEFORE the markers go so a validated Windows
    base-interpreter launch (VIRTUAL_ENV -> <repo>/venv) can still prove ownership."""
    _strip_hermes_owned_pythonpath(env)
    for _marker in _ACTIVE_VENV_MARKER_VARS:
        env.pop(_marker, None)


def _sealed_payload_generations(generations: Path) -> bool:
    """True when *generations* is a sealed payload's own dependency tree, not PM's.

    A payload ships its environment beside its bundle manifest, so
    ``<payload>/state/environments/<name>/venv`` is the payload's runtime rather than a PM
    generation. Manifest existence is the same test ``pm.install.sealed`` and
    ``pm.environments.store_root`` use to recognise a payload root, and the probe is
    deliberately shallow: PM's own generations live under the per-install state dir
    (``<HERMES_HOME>/installs/<key>/environments``), whose parents carry no manifest.
    """
    for root in (generations.parent, generations.parent.parent):
        try:
            if (root / "manifest.json").is_file():
                return True
        except OSError:
            continue
    return False


def _hermes_generation_roots() -> tuple[Path, ...]:
    """``<install>/environments`` — the dir PM writes every dependency generation under.

    Missing from the ownership test below until now, which is the leak: a generation other
    than ``sys.prefix``'s and the one ``facts.json`` currently selects is written by
    ``pm.environments.activate_dependencies`` straight onto ``os.environ['PYTHONPATH']``, and
    a provenance test built from those two alone does not recognise it. A superseded
    ``pythonX.Y/site-packages`` then reaches a child interpreter of a different version and
    its compiled extension modules vanish (``ModuleNotFoundError`` from inside an
    otherwise-intact package).

    Empty for a sealed payload (see :func:`_sealed_payload_generations`): its own runtime
    lives under the payload's state dir and must survive the strip, while a superseded PM
    generation still must not."""
    try:
        from pm.environments import install_state_dir

        generations = (install_state_dir(Path(__file__).resolve().parents[2]) / "environments")
        generations = generations.resolve()
    except Exception:
        return ()
    if not generations.is_dir() or _sealed_payload_generations(generations):
        return ()
    return (generations,)


def _is_hermes_generation_entry(entry: str, generation_roots: tuple[Path, ...]) -> bool:
    """True when *entry* sits under ``<install>/environments/<generation>/venv``.

    PM owns that subtree exclusively, so a PYTHONPATH entry inside it is Hermes-owned no
    matter which generation is live. Only ``venv`` is claimed — a generation's ``workspace``
    stays a user path, matching the "never descendants" rule in the caller."""
    for generations in generation_roots:
        try:
            relative = Path(entry).resolve().relative_to(generations)
        except (OSError, ValueError):
            continue
        if len(relative.parts) >= 2 and relative.parts[1] == "venv":
            return True
    return False


def _strip_hermes_owned_pythonpath(env: dict) -> None:
    """Remove Hermes-owned PYTHONPATH entries: only exact matches of the repo root
    (any launcher spelling) and runtime site-packages — never descendants, which are
    user paths. Empty components (= cwd) and everything else are preserved.

    Everything else -- user libs, Nix plugin paths, a pythonX.Y/site-packages entry meant for a DIFFERENT
    child version -- is preserved byte-for-byte: ownership is decided by path provenance, never by a
    cross-version heuristic (#74817 follow-up).

    One deliberate exception to "never descendants": ``environments/<generation>/venv``.
    A superseded generation is neither ``sys.prefix`` nor ``selected_venv``, so the exact-match
    test alone lets a dead pythonX.Y site-packages through -- and an external child interpreter
    of another version then loads that generation's compiled extensions and breaks. PM writes
    nothing else under ``environments/``, so claiming the ``venv`` subtree is provenance, not a
    version heuristic. That claim is skipped entirely for a sealed payload's state dir, whose
    ``environments`` tree is the payload's own runtime rather than a PM generation.
    """
    pp = env.get("PYTHONPATH")
    if not pp:
        return
    owned_paths = [*_get_hermes_site_packages(env), *_state()._hermes_repo_root_aliases]
    generation_roots = _hermes_generation_roots()
    entries = pp.split(os.pathsep)
    stripped = [
        e
        for e in entries
        if e
        and (
            any(_same_path(Path(e), p) for p in owned_paths)
            or _is_hermes_generation_entry(e, generation_roots)
        )
    ]
    kept = [e for e in entries if e not in stripped]
    if kept:
        env["PYTHONPATH"] = os.pathsep.join(kept)
    else:
        env.pop("PYTHONPATH", None)
    if stripped:
        logger.debug("Stripped Hermes-owned entries from PYTHONPATH: %s", stripped)
