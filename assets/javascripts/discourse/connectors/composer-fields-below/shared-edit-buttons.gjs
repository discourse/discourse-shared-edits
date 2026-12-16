import Component from "@glimmer/component";
import { action } from "@ember/object";
import { service } from "@ember/service";
import DButton from "discourse/components/d-button";

export default class SharedEditButtons extends Component {
  @service composer;
  @service sharedEditManager;

  @action
  endSharedEdit() {
    this.composer.close();
  }

  <template>
    {{#if @outletArgs.model.creatingSharedEdit}}
      <div class="leave-shared-edit">
        {{#if this.sharedEditManager.blockedWordsMessage}}
          <span class="leave-shared-edit__notice">
            {{this.sharedEditManager.blockedWordsMessage}}
          </span>
        {{/if}}
        <DButton
          @action={{this.endSharedEdit}}
          @disabled={{if this.sharedEditManager.blockedWordsMessage true}}
          @label="shared_edits.done"
          class="btn-primary"
        />
      </div>
    {{/if}}
  </template>
}
