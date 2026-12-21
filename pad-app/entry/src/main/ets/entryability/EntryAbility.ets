import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';

const DOMAIN = 0x0000;

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | null = null;

  private applyFullScreen(win: window.Window | null): void {
    if (win === null) {
      return;
    }
    win.setWindowLayoutFullScreen(true).catch((err: BusinessError) => {
      hilog.error(DOMAIN, 'MacMiniRemote', 'Failed to set full screen. Cause: %{public}s', JSON.stringify(err));
    });
    win.setWindowSystemBarEnable([]).catch((err: BusinessError) => {
      hilog.error(DOMAIN, 'MacMiniRemote', 'Failed to hide system bars. Cause: %{public}s', JSON.stringify(err));
    });
    win.setSpecificSystemBarEnabled('navigationIndicator', false).catch((err: BusinessError) => {
      hilog.error(DOMAIN, 'MacMiniRemote', 'Failed to hide navigation indicator. Cause: %{public}s', JSON.stringify(err));
    });
  }

  onCreate(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'MacMiniRemote', '%{public}s', 'Ability onCreate');
  }

  onDestroy(): void {
    hilog.info(DOMAIN, 'MacMiniRemote', '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, 'MacMiniRemote', '%{public}s', 'Ability onWindowStageCreate');
    windowStage.getMainWindow((err: BusinessError, win: window.Window) => {
      if (err.code) {
        hilog.error(DOMAIN, 'MacMiniRemote', 'Failed to get main window. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      this.mainWindow = win;
      this.applyFullScreen(win);
    });
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'MacMiniRemote', 'Failed to load content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, 'MacMiniRemote', 'Succeeded in loading the content.');
      this.applyFullScreen(this.mainWindow);
    });
  }

  onWindowStageDestroy(): void {
    this.mainWindow = null;
    hilog.info(DOMAIN, 'MacMiniRemote', '%{public}s', 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(DOMAIN, 'MacMiniRemote', '%{public}s', 'Ability onForeground');
    this.applyFullScreen(this.mainWindow);
  }

  onBackground(): void {
    hilog.info(DOMAIN, 'MacMiniRemote', '%{public}s', 'Ability onBackground');
  }
}
