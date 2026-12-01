// src/patches/gameContextMenu.tsx
// Injects a "Proton Pulse..." menu item into the game library context menu.
// Context menu injection pattern (afterPatch + findModuleByExport) adapted from
// decky-steamgriddb by SteamGridDB (GPL-3.0-or-later):
// https://github.com/SteamGridDB/decky-steamgriddb
import {
  afterPatch,
  fakeRenderComponent,
  findInReactTree,
  findInTree,
  findModuleByExport,
  findVar,
  MenuItem,
  Navigation,
  Patch,
  showModal,
} from '@decky/ui';
import { SystemRequirementsCompareModal } from '../components/ReportDetailModal';
import type { FC } from 'react';
import type { Export } from '@decky/ui';
import { pageState, dispatchNavigate, rememberReturnPath } from '../lib/pageState';
import { logFrontendEvent } from '../lib/logger';
import { t } from '../lib/i18n';
import { selectMenuAppContext } from '../lib/gameContext';

// --- Find Steam's LibraryContextMenu component ---

// This runs against Steam's bundled code by string match. The Vite-based Steam
// beta (Decky 4 / @decky/ui 5) renamed and re-bundled its modules, so the
// lookup may find nothing there. Return null instead of throwing: a throw at
// import time would stop the whole plugin from loading over one menu entry.
export function findLibraryContextMenu(): any | null {
  try {
    const mod = findModuleByExport(
      (e: Export) => e?.toString && e.toString().includes('().LibraryContextMenu')
    );
    if (!mod) {
      // Expected on the Vite-based client; patchAnyGameContextMenu falls back
      // to findViteGameContextMenu, which warns if that fails too.
      void logFrontendEvent('DEBUG', 'gameContextMenu: legacy LibraryContextMenu module not found, trying Vite lookup', {
        source: "findModuleByExport('().LibraryContextMenu')",
      });
      return null;
    }
    const sibling = (Object.values(mod) as any[]).find((s: any) => s?.toString().includes('navigator:'));
    if (!sibling) {
      void logFrontendEvent('WARNING', 'gameContextMenu: LibraryContextMenu render sibling not found, menu entry disabled', {
        source: 'module export containing navigator:', exportCount: Object.keys(mod).length,
      });
      return null;
    }
    return fakeRenderComponent(sibling as FC).type ?? null;
  } catch (e) {
    void logFrontendEvent('WARNING', 'gameContextMenu: LibraryContextMenu lookup threw, menu entry disabled', {
      reason: String(e),
    });
    return null;
  }
}

// --- Helpers ---

// Only patch the game library context menu, not screenshot or other menus.
const isGameContextMenu = (items: any[]): boolean => {
  if (!items?.length) return false;
  return !!findInReactTree(
    items,
    (x: any) => x?.props?.onSelected &&
      x.props.onSelected.toString().includes('launchSource')
  );
};

// Remove stale injected items to prevent duplicates on re-renders.
const removeDupe = (items: any[]): void => {
  for (const key of ['proton-pulse-configure', 'proton-pulse-sysreq']) {
    const idx = items.findIndex((x: any) => x?.key === key);
    if (idx !== -1) items.splice(idx, 1);
  }
};

const summarizeAppLike = (value: any): Record<string, unknown> | null => {
  if (!value || typeof value !== 'object') return null;
  const summary: Record<string, unknown> = {};
  const keys = [
    'appid',
    'display_name',
    'sort_as',
    'selected_clientid',
    'clientid',
    'gameid',
    'parent_appid',
    'base_appid',
    'icon_hash',
    'library_capsule',
    'is_installing',
    'third_party_mod',
  ];
  for (const key of keys) {
    if (key in value) summary[key] = value[key];
  }
  if (typeof value.BIsShortcut === 'function') {
    try {
      summary.is_shortcut = value.BIsShortcut();
    } catch {
      // ignore helper failures
    }
  }
  return Object.keys(summary).length ? summary : null;
};

const flattenInterestingFields = (
  value: any,
  prefix = '',
  depth = 0,
  out: Record<string, unknown> = {}
): Record<string, unknown> => {
  if (!value || typeof value !== 'object' || depth > 2) return out;
  for (const [rawKey, rawVal] of Object.entries(value)) {
    const key = String(rawKey);
    const path = prefix ? `${prefix}.${key}` : key;
    const lowered = key.toLowerCase();
    const interesting =
      lowered.includes('appid') ||
      lowered.includes('app_id') ||
      lowered.includes('gameid') ||
      lowered.includes('parent') ||
      lowered.includes('base') ||
      lowered.includes('canon') ||
      lowered.includes('launch') ||
      lowered.includes('shortcut');

    if (
      interesting &&
      (typeof rawVal === 'string' || typeof rawVal === 'number' || typeof rawVal === 'boolean')
    ) {
      out[path] = rawVal;
      continue;
    }

    if (rawVal && typeof rawVal === 'object' && !Array.isArray(rawVal)) {
      flattenInterestingFields(rawVal, path, depth + 1, out);
    }
  }
  return out;
};

const probeSteamAppDetails = async (appid: number): Promise<void> => {
  const steamApps = (globalThis as any).SteamClient?.Apps;
  if (!steamApps?.RegisterForAppDetails) {
    await logFrontendEvent('DEBUG', 'Steam app details probe unavailable', { appId: appid });
    return;
  }

  await new Promise<void>((resolve) => {
    let settled = false;
    let timeoutId: ReturnType<typeof setTimeout> | null = null;
    let unregister = () => {};

    const finish = async (context: Record<string, unknown>) => {
      if (settled) return;
      settled = true;
      if (timeoutId) clearTimeout(timeoutId);
      try {
        unregister();
      } catch {
        // ignore unregister failures
      }
      await logFrontendEvent('DEBUG', 'Steam app details probe result', {
        appId: appid,
        ...context,
      });
      resolve();
    };

    try {
      const registration = steamApps.RegisterForAppDetails(appid, (details: any) => {
        void finish({
          topLevelKeys: details && typeof details === 'object' ? Object.keys(details).slice(0, 40) : [],
          interestingFields: flattenInterestingFields(details),
        });
      });
      unregister = registration?.unregister ?? (() => {});
      timeoutId = setTimeout(() => {
        void finish({ timedOut: true });
      }, 500);
    } catch (error) {
      void finish({
        error: error instanceof Error ? error.message : String(error),
      });
    }
  });
};

const summarizeContext = (component: any, items: any[]): Record<string, unknown> => {
  const outerOverview = component?._owner?.pendingProps?.overview ?? null;
  const itemOverview = findInTree(
    items,
    (x: any) => x?.overview && typeof x.overview === 'object',
    { walkable: ['_owner', 'pendingProps', 'props', 'children'] }
  )?.overview;
  const itemApp = findInTree(
    items,
    (x: any) => x?.app && typeof x.app === 'object',
    { walkable: ['props', 'children'] }
  )?.app;

  return {
    outerOverview: summarizeAppLike(outerOverview),
    itemOverview: summarizeAppLike(itemOverview),
    itemApp: summarizeAppLike(itemApp),
  };
};

const resolveAppIdFromRoute = (): number => {
  const pathname = globalThis.location?.pathname ?? '';
  const match = pathname.match(/\/(?:routes\/)?library\/app\/(\d+)/);
  return match ? parseInt(match[1], 10) : 0;
};

const resolveAppIdFromItems = (items: any[], appid: number): number => {
  let updatedAppId = appid;

  const parentOverview = items.find(
    (item: any) =>
      item?._owner?.pendingProps?.overview?.appid &&
      item._owner.pendingProps.overview.appid !== appid
  );
  if (parentOverview?._owner?.pendingProps?.overview?.appid) {
    updatedAppId = parentOverview._owner.pendingProps.overview.appid;
  }

  if (updatedAppId === appid) {
    const app = findInTree(
      items,
      (x: any) => typeof x?.app?.appid === 'number' && x.app.appid > 0,
      { walkable: ['props', 'children'] }
    );
    if (typeof app?.app?.appid === 'number') {
      updatedAppId = app.app.appid;
    }
  }

  return updatedAppId;
};

const resolveInitialAppId = (component: any): number => {
  const ownerAppId = component?._owner?.pendingProps?.overview?.appid;
  if (typeof ownerAppId === 'number' && ownerAppId > 0) return ownerAppId;

  const foundApp = findInTree(
    component?.props?.children,
    (x: any) => typeof x?.app?.appid === 'number' && x.app.appid > 0,
    { walkable: ['props', 'children'] }
  );
  if (typeof foundApp?.app?.appid === 'number') return foundApp.app.appid;

  return 0;
};

const injectMenuItem = (
  items: any[],
  initialAppId: number,
  contextSummary: Record<string, unknown>
): void => {
  // Insert before "Properties..." to match SteamGridDB position.
  const propertiesIdx = items.findIndex((item: any) =>
    findInReactTree(
      item,
      (x: any) => x?.onSelected && x.onSelected.toString().includes('AppProperties')
    )
  );
  const insertAt = propertiesIdx !== -1 ? propertiesIdx : items.length;

  const focusedAppIdAtInject = pageState.focusedAppId ?? 0;
  const menuItems: any[] = [
    <MenuItem
      key="proton-pulse-configure"
      onSelected={() => {
        const focusedAppId = pageState.focusedAppId ?? 0;
        const focusedAppName = pageState.focusedAppName ?? '';
        const routeAppId = resolveAppIdFromRoute();
        const treeAppId = resolveAppIdFromItems(items, initialAppId);
        const steamOverview =
          (globalThis as any).SteamClient?.Apps?.GetAppOverviewByAppID?.(
            treeAppId || routeAppId || initialAppId || focusedAppId
          ) ?? null;
        const lookedUpAppName =
          steamOverview?.display_name ?? '';
        const { appId: appid, appName } = selectMenuAppContext({
          focusedAppId,
          focusedAppName,
          initialAppId,
          lookedUpAppName,
          routeAppId,
          treeAppId,
        });
        if (!appid) {
          void logFrontendEvent('WARNING', 'Game context menu selection missing app id');
          return;
        }
        void logFrontendEvent('INFO', 'Game context menu selected', {
          appId: appid,
          appName,
          initialAppId: initialAppId || null,
          focusedAppId: focusedAppId || null,
          routeAppId: routeAppId || null,
          treeAppId: treeAppId || null,
          pathname: globalThis.location?.pathname ?? '',
          steamOverview: summarizeAppLike(steamOverview),
          ...contextSummary,
        });
        void probeSteamAppDetails(appid);
        rememberReturnPath(globalThis.location?.pathname);
        dispatchNavigate({ tab: 'manage-game', appId: appid, appName });
        Navigation.Navigate('/proton-pulse');
      }}
    >
      Proton Pulse
    </MenuItem>,
  ];

  if (focusedAppIdAtInject) {
    const focusedAppName = pageState.focusedAppName ?? '';
    menuItems.push(
      <MenuItem
        key="proton-pulse-sysreq"
        onSelected={() => {
          showModal(
            <SystemRequirementsCompareModal
              appId={focusedAppIdAtInject}
              appName={focusedAppName}
            />
          );
        }}
      >
        {t().nav.systemRequirements}
      </MenuItem>
    );
  }

  items.splice(insertAt, 0, ...menuItems);
};

const patchMenuItems = (
  component: any,
  items: any[],
  initialAppId: number
): void => {
  injectMenuItem(items, initialAppId, summarizeContext(component, items));
};

// --- Patch factory ---

export function patchGameContextMenu(LibraryContextMenuComponent: any): {
  unpatch(): void;
} {
  if (!LibraryContextMenuComponent?.prototype) {
    return { unpatch: () => { /* nothing was patched */ } };
  }
  const patches: { outer?: Patch; inner?: Patch; unpatch(): void } = {
    unpatch: () => { /* filled below */ },
  };

  patches.outer = afterPatch(
    LibraryContextMenuComponent.prototype,
    'render',
    (_: Record<string, unknown>[], component: any) => {
      const initialAppId = resolveInitialAppId(component);
      if (!patches.inner) {
        patches.inner = afterPatch(component, 'type', (_: any, ret: any) => {
          afterPatch(ret.type.prototype, 'render', (_: any, ret2: any) => {
            const menuItems = ret2.props.children[0];
            if (!isGameContextMenu(menuItems)) return ret2;
            try { removeDupe(menuItems); } catch { return ret2; }
            patchMenuItems(component, menuItems, initialAppId);
            return ret2;
          });

          afterPatch(ret.type.prototype, 'shouldComponentUpdate', ([nextProps]: any, shouldUpdate: any) => {
            try { removeDupe(nextProps.children); } catch { return shouldUpdate; }
            if (shouldUpdate === true) patchMenuItems(component, nextProps.children, initialAppId);
            return shouldUpdate;
          });

          return ret;
        });
      } else {
        // subsequent renders, splice directly
        if (component.props?.children) {
          try { removeDupe(component.props.children); } catch { /* ignore */ }
          injectMenuItem(
            component.props.children,
            initialAppId,
            summarizeContext(component, component.props.children)
          );
        }
      }

      return component;
    }
  );

  patches.unpatch = () => {
    patches.outer?.unpatch();
    patches.inner?.unpatch();
  };

  return patches;
}

// --- Vite-based Steam (Decky 4 / @decky/ui 5) ---
//
// The new client has no "().LibraryContextMenu" export. The game context menu
// is a MobX observer class held in a module scope (not exported), rendered as
// <Menu label>{primary action, favorites, collections, Manage submenu, ...,
// Properties}</Menu>. MobX swaps render() per instance on first call, so
// patching prototype.render only catches the first render. BuildManageSubmenu
// is a plain prototype method render() calls every time, and its return value
// sits directly in the menu's children, so returning [manage, ...ours] puts
// the entries right after Manage (before Properties), outside the submenu.
// Found by method names, not the minified class name, so it survives rebuilds.
// Verified on Bazzite, Steam public beta + Decky 4.0.0-pre1, 2026-12-01.

export function findViteGameContextMenu(): any | null {
  try {
    const cls = findVar(
      (v: any) =>
        typeof v === 'function' &&
        typeof v.prototype?.BuildManageSubmenu === 'function' &&
        typeof v.prototype?.GetPrimaryActionMenuItem === 'function'
    );
    if (!cls) {
      void logFrontendEvent('WARNING', 'gameContextMenu: Vite game menu class not found, menu entry disabled', {
        source: 'findVar(prototype.BuildManageSubmenu + GetPrimaryActionMenuItem)',
      });
      return null;
    }
    return cls;
  } catch (e) {
    void logFrontendEvent('WARNING', 'gameContextMenu: Vite game menu lookup threw, menu entry disabled', {
      reason: String(e),
    });
    return null;
  }
}

export function patchViteGameContextMenu(menuClass: any): { unpatch(): void } {
  if (!menuClass?.prototype) {
    return { unpatch: () => { /* nothing was patched */ } };
  }
  const patch = afterPatch(menuClass.prototype, 'BuildManageSubmenu', function (this: any, _args: any[], ret: any) {
    try {
      // Multi-select menus act on several games; Proton Pulse is per game.
      const targets = typeof this?.GetTargetApps === 'function' ? this.GetTargetApps() : null;
      if (Array.isArray(targets) && targets.length !== 1) return ret;
      const appid = this?.props?.overview?.appid;
      const initialAppId = typeof appid === 'number' && appid > 0 ? appid : 0;
      const items: any[] = [ret];
      injectMenuItem(items, initialAppId, {
        source: 'vite:BuildManageSubmenu',
        launchSource: this?.props?.launchSource ?? null,
        omitPrimaryAction: !!this?.props?.omitPrimaryAction,
      });
      return items;
    } catch (e) {
      void logFrontendEvent('WARNING', 'gameContextMenu: Vite menu injection failed', { reason: String(e) });
      return ret;
    }
  });
  void logFrontendEvent('DEBUG', 'gameContextMenu: patched Vite game menu', { method: 'BuildManageSubmenu' });
  return { unpatch: () => patch.unpatch() };
}

/** Patch whichever game context menu this Steam client has. */
export function patchAnyGameContextMenu(): { unpatch(): void } {
  const legacy = findLibraryContextMenu();
  if (legacy) return patchGameContextMenu(legacy);
  return patchViteGameContextMenu(findViteGameContextMenu());
}
