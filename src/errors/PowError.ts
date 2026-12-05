import {
  MessageFlags,
  type APIEmbed,
  type InteractionReplyOptions,
  type MessageReplyOptions,
} from 'discord.js'

export class PowError extends Error {
  get embed(): APIEmbed {
    return {
      color: 0xff0000,
      title: this.name,
      description: this.message,
    }
  }
  toInteractionReplyOptions(): InteractionReplyOptions {
    return {
      embeds: [this.embed],
      flags: MessageFlags.Ephemeral,
    }
  }
  toMessageReplyOptions(): MessageReplyOptions {
    return {
      embeds: [this.embed],
    }
  }
}
